import XCTest
@testable import LilaCompiler

final class LilaUpwardsBorrowPhase3Tests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func runAndAssert(
        _ source: String,
        expectedOutput: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let out = try await run(source)
        XCTAssertEqual(out, expectedOutput, file: file, line: line)
    }

    private func assertCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        validate: ((LilaCompileError) -> Void)? = nil
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected LilaCompileError, but succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            if let substring {
                XCTAssertTrue(
                    err.description.contains(substring),
                    "Expected '\(err.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
            validate?(err)
        } catch {
            if substring != nil {
                XCTFail("Expected LilaCompileError containing '\(substring!)', got \(error)", file: file, line: line)
                return
            }
            if validate != nil {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            // Wait: keep strict LilaCompileError check unless parse error helper used!
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertSyntaxOrCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected syntax or compile error, but succeeded", file: file, line: line)
        } catch is LilaCompileError {
            return
        } catch is LilaParseError {
            return
        } catch is LilaSyntaxError {
            return
        } catch {
            XCTFail("Expected syntax/compile error, got \(error)", file: file, line: line)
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

    private func assertRuntimeTrap(
        _ source: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected LilaRuntimeError, but succeeded", file: file, line: line)
        } catch let err as LilaRuntimeError {
            XCTAssertTrue(
                err.description.contains(substring),
                "Expected '\(err.description)' to contain '\(substring)'",
                file: file,
                line: line
            )
        } catch {
            XCTFail("Expected LilaRuntimeError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Section 1: Cross-Cutting Soundness Rules

    func testSection1TransitiveReadOnlyAndDirectShallowMutability() async throws {
        // Direct local `let p: single mut ptr` retains shallow mutability; synchronized objects stay callable.
        try await runAndAssert("""
        @sideEffects(none)
        synchronized object AtomicCounter {
            var count: Int
            fn init(start: Int) { self.count := start }
            public fn get() -> Int = self.count
            public mutating fn inc() { self.count := self.count + 1 }
        }
        object Box {
            public var value: Int
            fn init(v: Int) { self.value := v }
            public mutating fn bump() { self.value := self.value + 1 }
        }
        object SyncWrap {
            public let counter: AtomicCounter
            fn init(c: AtomicCounter) { self.counter := c }
        }
        fn main() {
            let p: single mut ptr Box := Box(10)
            p.bump()
            p.value := p.value + 5
            println(p.value)

            let wrap := SyncWrap(AtomicCounter(100))
            wrap.counter.inc()
            println(wrap.counter.get())
        }
        """, expectedOutput: "16\n101\n")

        // Reading `h.items` through read-only `h` forbids mutation (`f(h, h)` aliasing prevention).
        await assertPointerError("""
        object Holder {
            public let items: single mut ptr Array<Int>
            fn init(takes items: single mut ptr Array<Int>) { self.items := takes items }
        }
        fn bad(a: Holder, b: Holder) {
            let s := a.items.asSlice()
            b.items.add(99)
            println(s[0])
        }
        fn main() {
            var arr: single mut ptr Array<Int> := [1, 2]
            let h := Holder(takes arr)
            bad(h, h)
        }
        """, code: .LP003)

        // Direct `let h: Holder` cannot mutate nested `h.items`.
        await assertPointerError("""
        object Holder {
            public let items: single mut ptr Array<Int>
            fn init(takes items: single mut ptr Array<Int>) { self.items := takes items }
        }
        fn main() {
            var arr: single mut ptr Array<Int> := [1, 2]
            let h := Holder(takes arr)
            h.items.add(3)
        }
        """, code: .LP003)
    }

    func testSection1MultiplePtrCoercionsAndViewsRejected() async {
        // `multiple mut ptr` -> `local ptr` / `local mut ptr` rejected with LP009
        await assertPointerError("""
        object Box {
            public var x: Int
            fn init(x: Int) { self.x := x }
        }
        fn takeLocal(p: local ptr Box) -> Int = p.x
        fn main() {
            var b: multiple mut ptr Box := Box(5)
            println(takeLocal(b))
        }
        """, code: .LP009)

        await assertPointerError("""
        object Box {
            public var x: Int
            fn init(x: Int) { self.x := x }
        }
        fn takeLocalMut(p: local mut ptr Box) { p.x := 1 }
        fn main() {
            var b: multiple mut ptr Box := Box(5)
            takeLocalMut(mut b)
        }
        """, code: .LP009)

        // Nested view derivation through `multiple mut ptr` rejected with LP009
        await assertPointerError("""
        struct Wrap {
            shared: multiple mut ptr Array<Int>
        }
        fn main() {
            var a: multiple mut ptr Array<Int> := [1, 2, 3]
            let w := Wrap(shared: a)
            let s := w.shared.slice(0, 2)
            println(s.count())
        }
        """, code: .LP009)

        await assertPointerError("""
        fn main() {
            var a: multiple mut ptr Array<Int> := [1, 2, 3]
            let p := a.at(0)
            println(p)
        }
        """, code: .LP009)

        await assertPointerError("""
        fn main() {
            var a: multiple mut ptr Array<Int> := [1, 2, 3]
            let pair := a.splitAtMut(1)
            println(pair.left.count())
        }
        """, code: .LP009)

        // `@lifetime` referencing `local multiple ptr` rejected with LP009
        await assertPointerError("""
        @lifetime(p)
        fn bad(p: local multiple ptr Array<Int>) -> local Slice<Int> {
            return p.asSlice()
        }
        fn main() {}
        """, code: .LP009)
    }

    func testSection1GlobalLocksStateAndInvocationAndReassignment() async throws {
        // Mutable global Read lock blocks @sideEffects(State), allows @pure and @sideEffects(IO.Console).
        try await runAndAssert("""
        var GLOB: Array<Int> := [10, 20, 30]
        @pure fn pureHelper(x: Int) -> Int = x + 1
        @sideEffects(IO.Console) fn logVal(x: Int) { println(x) }
        fn main() {
            let s := GLOB.slice(0, 2)
            logVal(pureHelper(s[0]))
        }
        """, expectedOutput: "11\n")

        await assertPointerError("""
        var GLOB: Array<Int> := [10, 20, 30]
        @sideEffects(State) fn mutateState() { GLOB.add(40) }
        fn main() {
            let s := GLOB.slice(0, 2)
            mutateState()
            println(s[0])
        }
        """, code: .LP007)

        // Intermediate mutable view locking (`ms` locked when `sub := ms.mutSlice(...)`)
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var ms := nums.asMutSlice()
            var sub := ms.mutSlice(1, 3)
            ms.set(0, 99)
            sub.set(0, 77)
        }
        """, code: .LP007)

        // Reassigning inner-scope view to outer-scope `var` view -> LP005
        await assertPointerError("""
        fn main() {
            var outer: Array<Int> := [1, 2, 3]
            var s := outer.asSlice()
            {
                let inner: Array<Int> := [4, 5, 6]
                s := inner.asSlice()
            }
            println(s[0])
        }
        """, code: .LP005)

        // `invocation` lock inheritance blocks mutation while invocation is in scope
        await assertPointerError("""
        @pure fn sumSlice(s: local Slice<Int>) -> Int = s[0] + s[1]
        @sideEffects(IO.Console)
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var inv := invocation sumSlice(nums.slice(0, 2))
            nums.add(4)
            println(execute(takes inv))
        }
        """, code: .LP007)

        // `@lifetime(arr)` missing `mut` for mutable return -> LP004
        await assertPointerError("""
        @lifetime(arr)
        fn badMut(arr: local mut ptr Array<Int>) -> local MutSlice<Int> {
            return arr.asMutSlice()
        }
        fn main() {}
        """, code: .LP004)
    }

    // MARK: - Section 2: In-Place Element Borrows (`at`, `atMut`, `swap`)

    func testSection2AtAtMutSwapAndNonCopyableElements() async throws {
        try await runAndAssert("""
        @sideEffects(IO.Console)
        object WorkItem {
            public var id: Int
            @sideEffects(IO.Console)
            deinit {
                println("drop")
                println(self.id)
            }
            fn init(id: Int) { self.id := id }
        }

        fn readGeneric<C: Contiguous<Item>>(c: C, idx: Int) -> Int {
            let p := c.at(idx)
            return p.val + 1
        }

        object Item {
            public var val: Int
            fn init(v: Int) { self.val := v }
        }

        fn bumpGeneric<M: MutContiguous<Int>>(c: local mut ptr M, i: Int, j: Int) {
            let _ := c.atMut(i)
            c.swap(i, j)
        }

        @sideEffects(none)
        synchronized object Counter {
            var n: Int
            fn init(n: Int) { self.n := n }
            public mutating fn inc() { self.n := self.n + 1 }
            public fn get() -> Int = self.n
        }

        fn main() {
            let items: Array<Item> := [Item(10), Item(20), Item(30)]
            println(readGeneric(items, 1))
            var nums: Array<Int> := [10, 20, 30]
            nums.swap(0, 2)
            println(nums[0])
            println(nums[2])

            var fx: FixedArray<Int, 3> := [5, 6, 7]
            bumpGeneric(mut fx, 0, 2)
            println(fx[0])
            println(fx[2])

            // Non-copyable single ptr elements: zero copies & zero spurious deinit during swap/at/atMut
            {
                var jobs: Array<single ptr WorkItem> := Array<single ptr WorkItem>()
                var w1: single ptr WorkItem := WorkItem(1)
                var w2: single ptr WorkItem := WorkItem(2)
                jobs.add(takes w1)
                jobs.add(takes w2)
                jobs.swap(0, 1)
                {
                    let first := jobs.at(0)
                    println(first.id)
                }
                {
                    var ms := jobs.asMutSlice()
                    let second := ms.atMut(1)
                    println(second.id)
                }
                {
                    var ms := jobs.asMutSlice()
                    ms.swap(0, 1)
                }
                println(jobs.at(0).id)
            }

            // Synchronized objects in Array with `.at` and `.atMut`
            var syncs: Array<Counter> := [Counter(1), Counter(5)]
            syncs.atMut(0).inc()
            println(syncs.at(0).get())
            println(syncs.at(1).get())
        }
        """, expectedOutput: "21\n30\n10\n7\n5\n2\n1\n1\ndrop\n2\ndrop\n1\n2\n5\n")

        // Cannot `takes` an element borrowed via `atMut`
        await assertPointerError("""
        object Box {
            public var v: Int
            fn init(v: Int) { self.v := v }
        }
        fn steal(takes b: single ptr Box) -> Int = b.v
        fn main() {
            var arr: Array<single ptr Box> := Array<single ptr Box>()
            var b: single ptr Box := Box(7)
            arr.add(takes b)
            let p := arr.atMut(0)
            println(steal(takes p))
        }
        """, code: .LP005)
    }

    // MARK: - Section 3: Disjoint Mutable Splitting (`splitAtMut` & `splitAt`)

    func testSection3SplitAtAndDisjointExclusivity() async throws {
        try await runAndAssert("""
        fn swapHalves(a: local mut ptr MutSlice<Int>, b: local mut ptr MutSlice<Int>) {
            let tmp := a[0]
            a.set(0, b[0])
            b.set(0, tmp)
        }

        fn sumPair(p: SlicePair<Int>) -> Int {
            return p.left[0] + p.right[0]
        }

        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4, 5, 6]
            {
                var pair := nums.splitAtMut(3)
                swapHalves(mut pair.left, mut pair.right)
                pair.left.set(1, pair.right.get(1) * 10)
                {
                    var sub := pair.left.splitAtMut(2)
                    sub.left.set(0, sub.left[0] + 100)
                    pair.right.set(2, pair.right[2] + 50)
                }
            }
            println(nums)

            let sp := nums.splitAt(3)
            println(sp.left.count())
            println(sp.right.count())
            println(sumPair(sp))
        }
        """, expectedOutput: "[104, 50, 3, 1, 5, 56]\n3\n3\n105\n")

        // Reject overlapping `pair.left` with `pair.left`
        await assertPointerError("""
        fn swapHalves(a: local mut ptr MutSlice<Int>, b: local mut ptr MutSlice<Int>) {
            a.set(0, b[0])
        }
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var pair := nums.splitAtMut(2)
            swapHalves(mut pair.left, mut pair.left)
        }
        """, code: .LP007)

        // Reject direct container access while `pair` is live
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var pair := nums.splitAtMut(2)
            nums.add(5)
            println(pair.left[0])
        }
        """, code: .LP007)

        // Reject assigning inner-scope view to `pair.left`
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var pair := nums.splitAtMut(2)
            {
                var temp: Array<Int> := [9, 8]
                pair.left := temp.mutSlice(0, 2)
            }
            println(pair.left[0])
        }
        """, code: .LP005)

        // Bounds traps for splitAt / splitAtMut
        await assertRuntimeTrap("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let p := nums.splitAt(4)
            println(p.left.count())
        }
        """, containing: "out of bounds")
    }

    // MARK: - Section 4: Stage 3A Borrowed `for` Loops & Read-Locking

    func testSection4Stage3ABorrowedLoopsAndReadLocks() async throws {
        try await runAndAssert("""
        object Item {
            public var val: Int
            fn init(v: Int) { self.val := v }
        }

        @lifetime(arr, fallback)
        fn findOrFallback(arr: Array<Item>, target: Int, fallback: local ptr Item) -> local ptr Item {
            for local item in arr {
                if item.val == target {
                    return item
                }
            }
            return fallback
        }

        isolated object Bag {
            isolated var items: Array<Item>
            fn init(items: Array<Item>) { self.items := items }
            public fn sumItems() -> Int {
                var total := 0
                for local item in self.items {
                    total := total + item.val
                }
                return total
            }
            public mutating fn addToAll(delta: Int) {
                for local mut item in self.items {
                    item.val := item.val + delta
                }
            }
        }

        fn makeItems() -> Array<Item> {
            return [Item(2), Item(4), Item(6)]
        }

        fn main() {
            var items: Array<Item> := [Item(10), Item(20), Item(30)]
            for local mut it in items {
                it.val := it.val + 1
            }
            let fb := Item(999)
            println(findOrFallback(items, 21, fb).val)
            println(findOrFallback(items, 777, fb).val)

            var tempSum := 0
            for local x in makeItems() {
                tempSum := tempSum + x.val
            }
            println(tempSum)

            var bag := Bag([Item(1), Item(2), Item(3)])
            bag.addToAll(10)
            println(bag.sumItems())
        }
        """, expectedOutput: "21\n999\n12\n36\n")

        // Reject mutating `nums` inside `for item in nums`
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            for item in nums {
                nums.clear()
            }
        }
        """, code: .LP007)

        // Reject mutating `ms` inside `for item in ms`
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.asMutSlice()
            for item in ms {
                ms.set(0, 1)
            }
        }
        """, code: .LP007)

        // Reject structural duck typing on `for local` (object does NOT declare `implements Contiguous<Int>`)
        await assertPointerError("""
        object DuckList {
            public var vals: Array<Int>
            fn init(v: Array<Int>) { self.vals := v }
            fn count() -> Int = self.vals.count()
            @lifetime(self)
            fn at(index: Int) -> local ptr Int = self.vals.at(index)
            @lifetime(self)
            fn asSlice() -> local Slice<Int> = self.vals.asSlice()
            @lifetime(self)
            fn splitAt(mid: Int) -> local SlicePair<Int> = self.vals.splitAt(mid)
        }
        fn main() {
            let d := DuckList([1, 2])
            for local x in d {
                println(x)
            }
        }
        """, code: .LP009)

        // Reject `for local mut` on read-only slice
        await assertPointerError("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let s := nums.asSlice()
            for local mut x in s {
                println(x)
            }
        }
        """, code: .LP009)

        // Reject `for local` returning element of temporary array
        await assertPointerError("""
        fn makeArr() -> Array<Int> = [1, 2]
        @lifetime(arr)
        fn bad(arr: Array<Int>) -> local ptr Int {
            for local x in makeArr() {
                return x
            }
            return arr.at(0)
        }
        fn main() {}
        """, code: .LP005)
    }

    // MARK: - Section 5: Extended `@lifetime(...)` (`immortal` & `copy source`)

    func testSection5ExtendedLifetimeImmortalAndCopy() async throws {
        try await runAndAssert("""
        let STATIC_LABEL: String := "LILA"
        let STATIC_NUMS: Array<Int> := [7, 8, 9]

        @lifetime(immortal)
        fn getStaticStr() -> local StringSlice {
            return std.string.asSlice(STATIC_LABEL)
        }

        @lifetime(immortal)
        fn getLiteralStr() -> local StringSlice {
            return std.string.asSlice("hello")
        }

        @lifetime(immortal)
        fn getStaticSlice() -> local Slice<Int> {
            return STATIC_NUMS.asSlice()
        }

        @lifetime(copy a, b)
        fn pickSlice(a: local Slice<Int>, b: Array<Int>, pickFirst: Bool) -> local Slice<Int> {
            if pickFirst {
                return a.slice(0, a.count())
            }
            return b.asSlice()
        }

        fn main() {
            let e := emptySlice<Int>()
            let es := emptyStringSlice()
            println(e.count())
            println(es.byteCount())
            println(getStaticStr().toString())
            println(getLiteralStr().toString())
            println(getStaticSlice()[1])

            // Narrowing loops with `@lifetime(copy self)`
            var nums: Array<Int> := [1, 2, 3, 4]
            {
                var s := nums.asSlice()
                var sum := 0
                while not s.isEmpty() {
                    sum := sum + s[0]
                    s := s.slice(1, s.count())
                }
                println(sum)
            }
            {
                var ms := nums.asMutSlice()
                while not ms.isEmpty() {
                    ms.set(0, ms[0] * 10)
                    ms := ms.mutSlice(1, ms.count())
                }
            }
            println(nums)

            // Mixed `@lifetime(copy a, b)`
            let other: Array<Int> := [100, 200]
            let picked := pickSlice(nums.asSlice(), other, false)
            println(picked[0])
        }
        """, expectedOutput: "0\n0\nLILA\nhello\n8\n10\n[10, 20, 30, 40]\n100\n")

        // Reject `@lifetime(immortal)` on mutable return type
        await assertPointerError("""
        @lifetime(immortal)
        fn bad(arr: local mut ptr Array<Int>) -> local MutSlice<Int> = arr.asMutSlice()
        fn main() {}
        """, code: .LP004)

        // Reject `@lifetime(immortal)` returning borrow of local variable
        await assertPointerError("""
        @lifetime(immortal)
        fn bad() -> local StringSlice {
            let loc := "local"
            return std.string.asSlice(loc)
        }
        fn main() {}
        """, code: .LP005)

        // Reject `@lifetime(immortal)` returning borrow of mutable `var` global
        await assertPointerError("""
        var MUT_GLOB: String := "mutable"
        @lifetime(immortal)
        @sideEffects(State)
        fn bad() -> local StringSlice = std.string.asSlice(MUT_GLOB)
        fn main() {}
        """, code: .LP005)

        // Reject `@lifetime(immortal)` returning borrow of `let` global containing `single mut ptr`
        await assertPointerError("""
        object PtrBox {
            public let items: single mut ptr Array<Int>
            fn init(takes items: single mut ptr Array<Int>) { self.items := takes items }
        }
        fn makeBox() -> PtrBox {
            var a: single mut ptr Array<Int> := [1, 2]
            return PtrBox(takes a)
        }
        let GLOB_BOX := makeBox()
        @lifetime(immortal)
        fn bad() -> local Slice<Int> = GLOB_BOX.items.asSlice()
        fn main() {}
        """, code: .LP005)
    }

    // MARK: - Section 6: `reflect.isLocal` & `LiThreads` Integration

    func testSection6ReflectIsLocalAndThreads() async throws {
        try await runAndAssert("""
        @sideEffects(none)
        synchronized object SyncObj {
            var v: Int
            fn init(v: Int) { self.v := v }
        }
        local struct LocalPairView {
            s: local Slice<Int>
        }
        alias SliceAlias = Slice<Int>

        fn main() {
            comptime {
                assert(reflect.isLocal(local ptr Int) == true, "local ptr Int")
                assert(reflect.isLocal(local mut ptr Int) == true, "local mut ptr Int")
                assert(reflect.isLocal(local multiple ptr Int) == true, "local multiple ptr Int")
                assert(reflect.isLocal(Slice<Int>) == true, "Slice<Int>")
                assert(reflect.isLocal(MutSlice<Int>) == true, "MutSlice<Int>")
                assert(reflect.isLocal(StringSlice) == true, "StringSlice")
                assert(reflect.isLocal(SlicePair<Int>) == true, "SlicePair<Int>")
                assert(reflect.isLocal(MutSlicePair<Int>) == true, "MutSlicePair<Int>")
                assert(reflect.isLocal(LocalPairView) == true, "LocalPairView")
                assert(reflect.isLocal(local ptr (Int) -> Int) == true, "local closure")
                assert(reflect.isLocal(SliceAlias) == true, "SliceAlias")

                assert(reflect.isLocal(Int) == false, "Int")
                assert(reflect.isLocal(String) == false, "String")
                assert(reflect.isLocal(Array<Int>) == false, "Array<Int>")
                assert(reflect.isLocal(single ptr Int) == false, "single ptr Int")
                assert(reflect.isLocal(multiple mut ptr Int) == false, "multiple mut ptr Int")
                assert(reflect.isLocal(SyncObj) == false, "SyncObj")

                assert(reflect.kind(Slice<Int>) == "object", "Slice kind")
                assert(reflect.kind(SlicePair<Int>) == "struct", "SlicePair kind")
            }
            println("ok")
        }
        """, expectedOutput: "ok\n")

        // Reject `LiThreads.launch` on invocation capturing a local view
        await assertCompileError("""
        open std.threads
        @pure fn readSlice(s: local Slice<Int>) -> Int = s[0]
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var inv := invocation readSlice(nums.asSlice())
            let t := launch(takes inv)
            println(join(takes t))
        }
        """)
    }

    // MARK: - Section 7: First-Class Range Expressions & Bracket Slicing

    func testSection7RangesAndBracketSlicing() async throws {
        try await runAndAssert("""
        fn main() {
            let r: Range<Int> := 0..<5
            let cr: ClosedRange<Int> := 1..5
            println(r)
            println(cr)
            println(r == 0..<5)
            println(cr != 1..4)

            // Precedence: arithmetic binds tighter than range; comparison binds looser
            let n := 4
            println(0..n - 1)
            println((0..<4) == (0..<(n)))

            // Comptime evaluation
            comptime {
                let c := 1..<3
                assert(c.start == 1, "c.start")
                assert(c.end == 3, "c.end")
            }

            // Native `for` over ranges (inline, stored, empty, extreme Int.max/Int.min without overflow)
            var sum := 0
            for i in 0..<5 {
                sum := sum + i
            }
            for j in cr {
                sum := sum + j
            }
            for empty1 in 5..<5 {
                sum := sum + 1000
            }
            for empty2 in 5..3 {
                sum := sum + 1000
            }
            var extremeCount := 0
            for hi in 9223372036854775806..9223372036854775807 {
                extremeCount := extremeCount + 1
            }
            for lo in (-9223372036854775807 - 1)..<(-9223372036854775806) {
                extremeCount := extremeCount + 1
            }
            println(sum)
            println(extremeCount)

            // Bracket slicing on Array, FixedArray, Slice, MutSlice
            var nums: Array<Int> := [10, 20, 30, 40, 50]
            println(nums[1..<4].toArray())
            println(nums[1..3].toArray())
            let subR := 2..<5
            println(nums[subR].toArray())
            println(nums[3..].toArray())
            println(nums[..<2].toArray())
            println(nums[..2].toArray())
            println(nums[..].count())

            var fx: FixedArray<Int, 4> := [5, 6, 7, 8]
            println(fx[1..<3].toArray())
            println(fx[1..2].toArray())

            {
                let s := nums.asSlice()
                println(s[1..<3].toArray())
            }
            {
                var ms := nums.asMutSlice()
                println(ms[2..].toArray())
            }
        }
        """, expectedOutput: """
        0..<5
        1..5
        true
        true
        0..3
        true
        25
        4
        [20, 30, 40]
        [20, 30, 40]
        [30, 40, 50]
        [40, 50]
        [10, 20]
        [10, 20, 30]
        5
        [6, 7]
        [6, 7]
        [20, 30]
        [30, 40, 50]

        """)

        // Bracket slice Read-locks container
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            let s := nums[1..<3]
            nums.add(5)
            println(s[0])
        }
        """, code: .LP007)

        // Reject chained range operators
        await assertSyntaxOrCompileError("""
        fn main() {
            let x := 1..2..3
        }
        """)

        // Reject `String` and `StringSlice` bracket slicing
        await assertCompileError("""
        fn main() {
            let s := "hello"
            let bad := s[0..<3]
        }
        """, containing: "bracket slicing is not supported")

        await assertCompileError("""
        fn main() {
            let s := "hello"
            let ss := std.string.asSlice(s)
            let bad := ss[0..<3]
        }
        """, containing: "bracket slicing is not supported")

        // Reject `Range<Int32>` in bracket slicing
        await assertCompileError("""
        fn main() {
            let arr: Array<Int> := [1, 2, 3]
            let r: Range<Int32> := Int32(0)..<Int32(2)
            let bad := arr[r]
        }
        """)

        // Reject assigning to bracket slice
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3, 4]
            arr[1..<3] := [8, 9]
        }
        """)

        // Reject `for local` over range
        await assertCompileError("""
        fn main() {
            let r := 0..<5
            for local i in r {
                println(i)
            }
        }
        """)

        // Runtime trap on `c[0..Int.max]` without signed overflow
        await assertRuntimeTrap("""
        fn main() {
            let arr: Array<Int> := [1, 2, 3]
            let bad := arr[0..9223372036854775807]
            println(bad.count())
        }
        """, containing: "out of bounds")
    }
}
