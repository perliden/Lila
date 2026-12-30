import XCTest
@testable import LilaCompiler

final class LilaLocalityPolymorphismTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        matching check: ((LilaCompileError) -> Bool)? = nil,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected compile error, but succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            if let check {
                XCTAssertTrue(
                    check(err),
                    "Unexpected LilaCompileError variant: \(err.description)",
                    file: file,
                    line: line
                )
            }
            if let substring {
                XCTAssertTrue(
                    err.description.localizedCaseInsensitiveContains(substring),
                    "Expected '\(err.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertParseError(
        _ source: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected parse error, but succeeded", file: file, line: line)
        } catch let err as LilaParseError {
            XCTAssertTrue(
                err.message.localizedCaseInsensitiveContains(substring),
                "Expected '\(err.message)' to contain '\(substring)'",
                file: file,
                line: line
            )
            XCTAssertNotNil(err.span, file: file, line: line)
        } catch {
            XCTFail("Expected LilaParseError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. Reject Cases: Syntax, Bounds, Recursive Unions, Sync Boundaries

    func testRejectParseErrorsAndContradictoryBounds() async {
        // Invalid `var` patterns
        await assertParseError("""
        fn main() {
            let opt := Optional<Int>.Some(1)
            match opt {
                Some(var _) => {}
                None => {}
            }
        }
        """, containing: "pattern")

        await assertParseError("""
        fn main() {
            let opt := Optional<Int>.Some(1)
            match opt {
                Some(var 42) => {}
                None => {}
            }
        }
        """, containing: "pattern")

        await assertParseError("""
        fn main() {
            let opt := Optional<Optional<Int>>.Some(Some(1))
            match opt {
                Some(var Some(x)) => { println(x) }
                _ => {}
            }
        }
        """, containing: "pattern")

        // Invalid type-level `local` and bare-borrow `<local? T>` applications
        await assertCompileError("""
        fn f(x: local Int) {}
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn f<local? T>(x: view T) {}
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn f<local? T>(x: mut T) {}
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Contradictory bounds (anything equal to or implying Escapable)
        for bound in ["Escapable", "Frozen", "Number", "Integer", "SignedInt", "UnsignedInt", "FloatingPoint"] {
            await assertCompileError("""
            fn f<local? T: \(bound)>(x: T) {}
            fn main() {}
            """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: bound)
        }

        // Escapable-only Array<view Int> & sync mut ptr inside user <local? T>
        await assertCompileError("""
        fn main() {
            var a: Array<view Int> := []
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        object Pair<local? A> {
            public let first: A
            public fn init(first: A) { self.first := first }
        }
        @effects(Contained)
        synchronized object Counter {
            isolated var n: Int := 0
            public mutating fn inc() { self.n := self.n + 1 }
            public fn get() -> Int = self.n
        }
        fn main() {
            let p := Pair<sync mut ptr Counter>(first: Counter())
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "sync mut ptr")
    }

    func testRejectRecursiveUnionsWithLocalOrPolymorphicLocality() async {
        // Direct recursive union with <local? T>
        await assertCompileError("""
        union BadList<local? T> =
            | Empty
            | Node(head: T, tail: BadList<T>)
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "recursive union")

        // Mutual recursion through struct
        await assertCompileError("""
        struct Wrap<local? T> {
            next: BadTree<T>
        }
        union BadTree<local? T> =
            | Leaf
            | Branch(w: Wrap<T>)
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "recursive union")

        // Non-generic recursive union with direct local payload
        await assertCompileError("""
        union LocalNode =
            | End
            | Link(v: view Int, rest: LocalNode)
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "recursive union")

        // Ordinary escapable recursive union instantiated with local payload via nested struct
        await assertCompileError("""
        struct Holder<local? T> {
            item: T
        }
        union Tree<T> =
            | Leaf
            | Node(val: T, next: Tree<T>)
        fn main() {
            let x := 10
            let vx: view Int := x
            let h := Holder<view Int>(vx)
            let t := Tree<Holder<view Int>>.Node(h, Tree<Holder<view Int>>.Leaf)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })
    }

    // MARK: - 2. Reject Cases: Universal Escape Guard, Cursor Locks & Aliasing

    func testRejectUniversalEscapeGuard() async {
        // Generic `p.first := rhs` from another parameter
        await assertCompileError("""
        struct Pair<local? A, local? B> {
            first: A
            second: B
        }
        fn setFirst<local? T>(p: mut Pair<T, T>, val: T) {
            p.first := val
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Concrete local object Cursor.reset storing external local slice into self.slice
        await assertCompileError("""
        local object Cursor {
            var s: local Slice<Int>
            public fn init(s: local Slice<Int>) { self.s := s }
            public mutating fn reset(to: local Slice<Int>) {
                self.s := to
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })
    }

    func testRejectCursorLocksMixedFieldGuardAndAliasing() async {
        // Writing to ms while `let sub := ms.slice(...)` is alive
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3, 4, 5, 6]
            var ms := arr.mutSlice(0, 6)
            let sub := ms.slice(2, 5)
            ms.set(0, 99)
            println(sub.count())
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Writing to ms while `let item := ms.tryAt(0)` is alive
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3]
            var ms := arr.mutSlice(0, 3)
            let item := ms.tryAt(0)
            ms.set(1, 20)
            match item {
                Some(v) => println(v)
                None => {}
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Mutating ms1/ms2 after @lifetime(copy a, copy b) pick
        await assertCompileError("""
        @lifetime(copy a, copy b)
        fn pick<local? T>(a: T, b: T, cond: Bool) -> T {
            if cond { return a }
            return b
        }
        fn main() {
            var a1: Array<Int> := [1, 2, 3, 4, 5]
            var a2: Array<Int> := [6, 7, 8, 9, 10]
            var ms1 := a1.mutSlice(0, 5)
            var ms2 := a2.mutSlice(0, 5)
            let chosen := pick(ms1.mutSlice(0, 5), ms2.mutSlice(0, 5), true)
            ms2.set(0, 99)
            println(chosen.count())
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Escaping elem via @lifetime(copy s) where helper over ms, then mutating ms
        await assertCompileError("""
        fn caller() -> Int {
            var arr: Array<Int> := [1, 2, 3, 4, 5]
            var ms := arr.mutSlice(0, 5)
            let elem := findElem(mut ms)
            ms.set(0, 99)
            return elem
        } where {
            @lifetime(copy s)
            fn findElem(s: mut MutSlice<Int>) -> view Int {
                match s.tryAt(0) {
                    Some(e) => return e
                    None => panic("empty")
                }
            }
        }
        fn main() { println(caller()) }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Mixed-field callee guard: local object returning borrow of owned Array under @lifetime(copy self)
        await assertCompileError("""
        local object Mixed {
            let owned: Array<Int>
            let borrowed: local Slice<Int>
            public fn init(owned: Array<Int>, borrowed: local Slice<Int>) {
                self.owned := owned
                self.borrowed := borrowed
            }
            @lifetime(copy self)
            public fn bad() -> view Int {
                return self.owned.at(0)
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "owned field")

        // Aliasing constructors, calls & splitAtMut
        await assertCompileError("""
        struct Pair<local? A, local? B> { first: A; second: B }
        fn main() {
            var arr: Array<Int> := [10, 20]
            let m := arr.atMut(0)
            let p := Pair(m, m)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        @lifetime(copy a, copy b)
        fn pick<local? T>(a: T, b: T, cond: Bool) -> T {
            if cond { return a }
            return b
        }
        fn main() {
            var arr: Array<Int> := [10, 20]
            let m := arr.atMut(0)
            let res := pick(m, m, true)
            println(res)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn takeBoth(a: mut MutSlice<Int>, b: mut MutSlice<Int>) {}
        fn main() {
            var arr: Array<Int> := [1, 2, 3, 4, 5, 6]
            var ms := arr.mutSlice(0, 6)
            let (var left, var right) := ms.splitAtMut(3)
            takeBoth(mut left, mut left)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3, 4, 5, 6]
            var ms := arr.mutSlice(0, 6)
            let (left, right) := ms.splitAtMut(3)
            ms.set(0, 99)
            println(left.count())
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })
    }

    // MARK: - 3. Reject Cases: Deep Immutability, Match Modes, Optional/Result/Try/Threads

    func testRejectDeepImmutabilityAndMatchModes() async {
        // view Pair<mut Point, Int>
        await assertCompileError("""
        struct Point { x: Int; y: Int }
        struct Pair<local? A, local? B> { first: A; second: B }
        fn bad(p: view Pair<mut Point, Int>) {
            p.first.x := 10
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // view Optional<mut Point> via match
        await assertCompileError("""
        struct Point { x: Int }
        fn bad(opt: view Optional<mut Point>) {
            match opt {
                Some(pt) => { pt.x := 5 }
                None => {}
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Nested struct projection through read-only self
        await assertCompileError("""
        struct Point { x: Int }
        struct Pair<local? A, local? B> { first: A; second: B }
        local object Holder {
            let pair: Pair<mut Point, Int>
            public fn init(pair: Pair<mut Point, Int>) { self.pair := pair }
            public fn bad() {
                self.pair.first.x := 10
            }
        }
        fn main() {}
        """, matching: { if case .mutatingInNonMutatingMethod(let m) = $0.kind { return m == "x" }; return false })

        // Nested match opt on Optional<mut Point>
        await assertCompileError("""
        struct Point { x: Int }
        fn main() {
            var pt := Point(x: 1)
            let opt := Optional<mut Point>.Some(mut pt)
            match opt {
                Some(p1) => {
                    match opt {
                        Some(p2) => { println(p2.x) }
                        None => {}
                    }
                    println(p1.x)
                }
                None => {}
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Some(var g) on addressable Optional<Guard<view Int>>
        await assertCompileError("""
        object Guard<local? T> {
            let v: T
            public fn init(v: T) { self.v := v }
            deinit {}
        }
        fn main() {
            let x := 10
            let vx: view Int := x
            var opt := Optional<Guard<view Int>>.Some(Guard(vx))
            match opt {
                Some(var g) => { println(g.v) }
                None => {}
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "ownership/deinit")

        // Some(var ms) on immutable let Optional<local MutSlice<Int>>
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3]
            let opt := Optional<local MutSlice<Int>>.Some(arr.mutSlice(0, 2))
            match opt {
                Some(var ms) => { ms.set(0, 99) }
                None => {}
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })
    }

    func testRejectOptionalResultEqTryLoopsPrintSyncAndThreads() async {
        // opt1 == opt2 on non-copyable Optional<mut Int> & Optional<local MutSlice<Int>>
        await assertCompileError("""
        fn main() {
            var x := 1
            var y := 1
            let o1 := Optional<mut Int>.Some(mut x)
            let o2 := Optional<mut Int>.Some(mut y)
            println(o1 == o2)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // take opt on Optional<view|mut|local|mut(single)>
        await assertCompileError("""
        fn main() {
            let x := 1
            let vx: view Int := x
            var opt := Optional<view Int>.Some(vx)
            let extracted := take opt
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn main() {
            var p: single mut ptr Int := 1
            let mp: mut (single mut ptr Int) := mut p
            var opt := Optional<mut (single mut ptr Int)>.Some(mp)
            let extracted := take opt
            let _ := opt.isNone()
        }
        """, matching: {
            if case .pointerError(let msg) = $0.kind {
                return msg.contains("use of moved variable 'opt' after 'take'")
            }
            return false
        })

        await assertCompileError("""
        fn main() {
            var p: single mut ptr Int := 1
            let mp: mut (single mut ptr Int) := mut p
            var opt := Optional<mut (single mut ptr Int)>.Some(mp)
            let m: mut Optional<mut (single mut ptr Int)> := mut opt
            let _ := take m
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // unwrapOr / expect / filter / unwrapOrElse / try gated on local Optional / Result
        await assertCompileError("""
        fn main() {
            let x := 1
            let y := 2
            let vx: view Int := x
            let vy: view Int := y
            let opt := Optional<view Int>.Some(vx)
            let _ := opt.unwrapOr(vy)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn f(s: local Slice<Int>) -> Int {
            let r: Result<Int, local Slice<Int>> := Err(s)
            return r.unwrapOrElse(fn (e: local Slice<Int>) -> Int = e.count())
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        @lifetime(copy s)
        fn helper(flag: Bool, s: local Slice<Int>) -> Result<local Slice<Int>, String> {
            if flag { return Ok(s) }
            return Err("fail")
        }
        @lifetime(copy s)
        fn caller(s: local Slice<Int>) -> Result<local Slice<Int>, String> {
            let got := try helper(true, s)
            return Ok(got)
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "try")

        // tryAt / tryAtMut on container holding sync mut ptr Counter
        await assertCompileError("""
        @effects(Contained)
        synchronized object Counter {
            isolated var c: Int := 0
            public mutating fn inc() { self.c := self.c + 1 }
            public fn get() -> Int = self.c
        }
        fn main() {
            var arr: Array<sync mut ptr Counter> := [Counter()]
            let _ := arr.tryAt(0)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        @effects(Contained)
        synchronized object Counter {
            isolated var c: Int := 0
            public mutating fn inc() { self.c := self.c + 1 }
            public fn get() -> Int = self.c
        }
        object Wrap implements MutContiguous<sync mut ptr Counter> {
            let inner: sync mut ptr Counter
            public fn count() -> Int = 1
            @lifetime(self)
            public fn asSlice() -> local Slice<sync mut ptr Counter> = emptySlice()
            @lifetime(self)
            public fn at(i: Int) -> view (sync mut ptr Counter) { panic("n/a") }
            @lifetime(self)
            public fn splitAt(mid: Int) -> (local Slice<sync mut ptr Counter>, local Slice<sync mut ptr Counter>) { panic("n/a") }
            @lifetime(mut self)
            public mutating fn asMutSlice() -> local MutSlice<sync mut ptr Counter> { panic("n/a") }
            @lifetime(mut self)
            public mutating fn atMut(i: Int) -> mut (sync mut ptr Counter) { panic("n/a") }
            public mutating fn swap(i: Int, j: Int) {}
            @lifetime(mut self)
            public mutating fn splitAtMut(mid: Int) -> (local MutSlice<sync mut ptr Counter>, local MutSlice<sync mut ptr Counter>) { panic("n/a") }
        }
        fn main() {
            var w := Wrap(inner: Counter())
            let _ := tryAtMut<sync mut ptr Counter, Wrap>(mut w, 0)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Unprintable local payload
        await assertCompileError("""
        fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f := inc
            let vf: view ((Int) -> Int) := f
            let opt := Optional<view ((Int) -> Int)>.Some(vf)
            println(opt)
        }
        """, matching: { if case .typeMismatch = $0.kind { return true }; return false })

        // for mut outer var capture & for view over temporary outer capture
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3]
            var best: Optional<mut Int> := None
            for mut item in arr {
                best := Some(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError("""
        fn makeTemp() -> Array<Int> = [1, 2, 3]
        fn main() {
            var best: Optional<view Int> := None
            for view item in makeTemp() {
                best := Some(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // std.threads.launch rejecting Optional<view Int>
        await assertCompileError("""
        open std.threads
        fn main() {
            let x := 10
            let v: view Int := x
            let h := std.threads.launch(fn () -> Optional<view Int> {
                return Some(v)
            })
            let _ := std.threads.join(take h)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })
    }

    // MARK: - 4. Accept Cases: Provenance, Cursor Locks, Match, APIs & Reflection

    func testAcceptCursorLocksNestedCopyChainsAndSplitAtMut() async throws {
        let source = """
        @lifetime(copy s)
        fn pickPositive(var s: local MutSlice<Int>) -> Optional<mut Int> {
            var i := 0
            while i < s.count() {
                if s.get(i) > 0 {
                    return s.tryAtMut(i)
                }
                i := i + 1
            }
            return None
        }

        fn swapTwo(a: mut MutSlice<Int>, b: mut MutSlice<Int>) {
            let t := a.get(0)
            a.set(0, b.get(0))
            b.set(0, t)
        }

        fn main() {
            var arr: Array<Int> := [-1, 5, 10, 20, 30, 40]
            {
                var ms := arr.mutSlice(0, 6)
                {
                    let sub := ms.slice(1, 4)
                    // Concurrent reads of ms allowed while Read cursorLock is active
                    println(ms.count())
                    println(ms.get(0))
                    println(sub.get(0))
                }
                // ms is immediately writable after sub exits scope
                ms.set(0, 99)

                // Simultaneous mutation of disjoint splitAtMut halves
                let (var left, var right) := ms.splitAtMut(3)
                swapTwo(mut left, mut right)
                println(left.get(0))
                println(right.get(0))
            }

            // Nested @lifetime(copy source) chain + outer lock preservation
            let found := pickPositive(arr.mutSlice(1, 5))
            match found {
                Some(v) => { println(v) }
                None => { println(-1) }
            }
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "6\n-1\n5\n20\n99\n5\n")
    }

    func testAcceptPairGenericsMatchModesTryAtPrintEqAndGuardDeinit() async throws {
        let source = """
        open std.optional
        open std.result

        struct Pair<local? A, local? B> {
            first: A
            second: B
        }

        @effects(IO, Blocking)
        object Guard<local? T> {
            public let val: T
            public fn init(val: T) { self.val := val }
            public mutating fn bump() {}
            deinit { println("deinit") }
        }

        @lifetime(copy s)
        fn findTarget(s: view Slice<Int>, target: view Int) -> Optional<view Int> {
            match s.tryAt(0) {
                Some(v) if v == target => return Some(v)
                _ => return None
            }
        }

        @lifetime(mut arr)
        fn trySliceMut(arr: mut Array<Int>, start: Int, end: Int) -> Optional<local MutSlice<Int>> {
            if start < 0 or end < start or end > arr.count() { return None }
            return Some(arr.mutSlice(start, end))
        }

        fn bumpFirst(a: mut Int, b: mut Int) {
            // Pair disjoint fields
        }

        fn main() {
            // 1. Disjoint fields in generic Pair<local MutSlice, local MutSlice>
            var arr1: Array<Int> := [10, 20, 30, 40]
            var arr2: Array<Int> := [1, 2]
            {
                var p := Pair(arr1.mutSlice(0, 2), arr2.mutSlice(0, 2))
                p.first.set(0, 11)
                p.second.set(1, 44)
            }
            {
                var ms4 := arr1.mutSlice(0, 4)
                let (left, right) := ms4.splitAtMut(2)
                var pDisjoint := Pair(left, right)
                pDisjoint.first.set(0, 11)
                pDisjoint.second.set(1, 44)
            }

            // 2. match temporary arr.tryAtMut(0) unlocks immediately at closing `}`
            match arr1.tryAtMut(0) {
                Some(elem) => { println(elem) }
                None => {}
            }
            arr1.set(0, 100)

            // 3. Some(var ms) via local trySliceMut helper + println(tryAt / tryAtMut)
            match trySliceMut(mut arr1, 0, 2) {
                Some(var ms) => { ms.set(1, 222) }
                None => {}
            }
            println(arr1.tryAt(0))
            println(arr1.tryAtMut(1))

            // 4. Guard<local? T> deinit: addressable -> view Guard, rvalue -> moved var g
            let base := 7
            let vBase: view Int := base
            var gOpt := Optional<Guard<view Int>>.Some(Guard(vBase))
            match gOpt {
                Some(gView) => { println(gView.val) }
                None => {}
            }
            match Optional<Guard<view Int>>.Some(Guard(vBase)) {
                Some(var gMoved) => {
                    gMoved.bump()
                    println(gMoved.val)
                }
                None => {}
            }

            // 5. Copyable read-only structural ==, Result partial combinators, and std.optional/result
            let x := 100
            let vx: view Int := x
            let o1 := Optional<view Int>.Some(arr1.at(0))
            let o2 := Optional<view Int>.Some(vx)
            println(o1 == o2)
            println(std.optional.isSome(o1))
            let s1 := arr1.slice(0, 2)
            let arrCopy: Array<Int> := [100, 222]
            println(Optional.Some(s1) == Optional.Some(arrCopy.asSlice()))

            let r1: Result<Int, local Slice<Int>> := Err(s1)
            println(std.result.isErr(r1))
            println(r1.unwrapOr(55))
            let r2: Result<view Int, String> := Err("bad")
            println(r2.err())
            let sFound := findTarget(arr1.asSlice(), vx)
            println(sFound.isSome())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(
            out,
            "11\nSome(value: 100)\nSome(value: 222)\n7\n7\ndeinit\ntrue\ntrue\ntrue\ntrue\n55\nSome(value: bad)\ntrue\ndeinit\n"
        )
    }

    func testAcceptCursorReadOnlyForViewOuterCaptureCustomTryAtAndReflect() async throws {
        let source = """
        local object Cursor {
            let slice: local Slice<Int>
            var idx: Int
            public fn init(slice: local Slice<Int>) {
                self.slice := slice
                self.idx := 0
            }
            @lifetime(copy self)
            public mutating fn nextOpt() -> Optional<view Int> {
                if self.idx >= self.slice.count() { return None }
                let cur := self.idx
                self.idx := self.idx + 1
                return self.slice.tryAt(cur)
            }
        }

        struct Item { score: Int }
        struct Cell { v: Int }
        @effects(Contained)
        object CustomBox implements MutContiguous<Cell> {
            public var a: Cell
            public var b: Cell
            public fn init(a: Cell, b: Cell) { self.a := a; self.b := b }
            @effects(Pure)
            public fn count() -> Int = 2
            @lifetime(self)
            @effects(Pure)
            public fn asSlice() -> local Slice<Cell> {
                panic("unused")
            }
            @lifetime(self)
            @effects(Pure)
            public fn at(index: Int) -> view Cell {
                if index == 0 {
                    let v: view Cell := self.a
                    return v
                }
                let v: view Cell := self.b
                return v
            }
            @lifetime(self)
            @effects(Pure)
            public fn splitAt(mid: Int) -> (local Slice<Cell>, local Slice<Cell>) {
                panic("unused")
            }
            @lifetime(mut self)
            public mutating fn asMutSlice() -> local MutSlice<Cell> {
                panic("unused")
            }
            @lifetime(mut self)
            public mutating fn atMut(index: Int) -> mut Cell {
                if index == 0 {
                    let m: mut Cell := mut self.a
                    return m
                }
                let m: mut Cell := mut self.b
                return m
            }
            public mutating fn swap(i: Int, j: Int) {}
            @lifetime(mut self)
            public mutating fn splitAtMut(mid: Int) -> (local MutSlice<Cell>, local MutSlice<Cell>) {
                panic("unused")
            }
        }

        struct Pair<local? A, local? B> { first: A; second: B }

        fn main() {
            // Read-only local object with mutating fn is copyable (`containsMutableLocal == false`)
            var items: Array<Int> := [3, 9, 4]
            var c := Cursor(items.asSlice())
            var cCopy := c
            match cCopy.nextOpt() {
                Some(v) => println(v)
                None => {}
            }

            // for view outer-var capture
            var entries: Array<Item> := [Item(score: 3), Item(score: 9), Item(score: 4)]
            var best: Optional<view Item> := None
            for view it in entries {
                if it.score > 5 { best := Some(it) }
            }
            println(best)

            // Free generic tryAt / tryAtMut on custom MutContiguous
            var box := CustomBox(Cell(v: 10), Cell(v: 20))
            match tryAt<Cell, CustomBox>(box, 1) {
                Some(vc) => println(vc.v)
                None => {}
            }
            match tryAtMut<Cell, CustomBox>(mut box, 0) {
                Some(m) => { m.v := 77 }
                None => {}
            }
            println(box.a.v)

            // FixedArray direct tryAt / tryAtMut
            var fa: FixedArray<Cell, 2> := FixedArray<Cell, 2>()
            fa.set(0, Cell(v: 1))
            fa.set(1, Cell(v: 2))
            println(fa.tryAt(5).isNone())
            match fa.tryAtMut(1) {
                Some(elem) => { elem.v := 88 }
                None => {}
            }
            println(fa.get(1).v)

            comptime {
                assert(reflect.isNoDeinit(Optional<Int>) == true, "Optional<Int> isNoDeinit")
                assert(reflect.isNoDeinit(Optional<view Int>) == true, "Optional<view Int> isNoDeinit")
                assert(reflect.hasDeinit(Optional<view Int>) == false, "Optional<view Int> hasDeinit")
                assert(reflect.isEscapable(Optional<view Int>) == false, "Optional<view Int> isEscapable")
                assert(reflect.isCopyable(Optional<view Int>) == true, "Optional<view Int> isCopyable")
                assert(reflect.isNoDeinit(single const ptr Int) == true, "single const ptr Int isNoDeinit")
                assert(reflect.isNoDeinit(view Int) == true, "view Int isNoDeinit")
                assert(reflect.hasDeinit(view Int) == false, "view Int hasDeinit")
                assert(reflect.isEscapable(view Int) == false, "view Int isEscapable")
                assert(reflect.isCopyable(view Int) == true, "view Int isCopyable")

                assert(reflect.isLocal(Optional<view Int>) == true, "Optional<view Int> isLocal")
                assert(reflect.isFrozen(Optional<view Int>) == false, "Optional<view Int> isFrozen")
                assert(reflect.kind(Optional<view Int>) == "union", "Optional<view Int> kind")
                match reflect.pointerAccess(Optional<view Int>) {
                    ReflectPointerAccess.NotAPointer => {}
                    _ => { compileError("expected NotAPointer") }
                }
                match reflect.pointerAccess(view Int) {
                    ReflectPointerAccess.Local => {}
                    _ => { compileError("expected Local") }
                }
                assert(reflect.isLocal(Result<local Slice<Int>, String>) == true, "Result local isLocal")
                assert(reflect.isLocal(Pair<Int, mut Int>) == true, "Pair local isLocal")
            }
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "3\nSome(value: Item(score: 9))\n20\n77\ntrue\n88\n")
    }
}
