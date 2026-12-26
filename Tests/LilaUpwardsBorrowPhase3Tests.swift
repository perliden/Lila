import XCTest
@testable import LilaCompiler

final class LilaUpwardsBorrowPhase3Tests: LilaTestCase {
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
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertCompileError(source, file: file, line: line) { err in
            guard case .pointerError = err.kind else {
                XCTFail("Expected pointerError, got \(err)", file: file, line: line)
                return
            }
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
        // Direct local `let p: single mut ptr` retains mutability; synchronized objects stay callable via `sync mut ptr`.
        try await runAndAssert("""
        @sideEffects(Contained)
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
        fn main() {
            let p: single mut ptr Box := Box(10)
            p.bump()
            p.value := p.value + 5
            println(p.value)

            let counter := AtomicCounter(100)
            counter.inc()
            println(counter.get())
        }
        """, expectedOutput: "16\n101\n")

        // Synchronized handle forbidden as user composite field
        await assertPointerError("""
        @sideEffects(Contained)
        synchronized object AtomicCounter {
            var count: Int := 0
        }
        object SyncWrap {
            public let counter: sync mut ptr AtomicCounter
            fn init(c: sync mut ptr AtomicCounter) { self.counter := c }
        }
        fn main() {}
        """)

        // Reading `h.items` through read-only `h` forbids mutation (`f(h, h)` aliasing prevention).
        await assertPointerError("""
        object Holder {
            public let items: single mut ptr Array<Int>
            fn init(take items: single mut ptr Array<Int>) { self.items := take items }
        }
        fn bad(a: Holder, b: Holder) {
            let s := a.items.asSlice()
            b.items.add(99)
            println(s[0])
        }
        fn main() {
            var arr: single mut ptr Array<Int> := [1, 2]
            let h := Holder(take arr)
            bad(h, h)
        }
        """)

        // Direct `let h: Holder` cannot mutate nested `h.items`.
        await assertPointerError("""
        object Holder {
            public let items: single mut ptr Array<Int>
            fn init(take items: single mut ptr Array<Int>) { self.items := take items }
        }
        fn main() {
            var arr: single mut ptr Array<Int> := [1, 2]
            let h := Holder(take arr)
            h.items.add(3)
        }
        """)
    }

    func testSection1MultiplePtrCoercionsAndViewsRejected() async {
        // `multiple mut ptr` and `local multiple ptr` are rejected everywhere in Milestone 1
        await assertSyntaxOrCompileError("""
        object Box {
            public var x: Int
            fn init(x: Int) { self.x := x }
        }
        fn takeLocal(p: view Box) -> Int = p.x
        fn main() {
            var b: multiple mut ptr Box := Box(5)
            println(takeLocal(b))
        }
        """)

        await assertSyntaxOrCompileError("""
        @lifetime(p)
        fn bad(p: local multiple ptr Array<Int>) -> local Slice<Int> {
            return p.asSlice()
        }
        fn main() {}
        """)

        // Mutating/exclusive view derivation through `multiple const ptr` rejected
        await assertPointerError("""
        fn main() {
            let a: multiple const ptr Array<Int> := [1, 2, 3]
            let (left, right) := a.splitAtMut(1)
            println(left.count())
        }
        """)
    }

    func testSection1GlobalLocksStateAndInvocationAndReassignment() async throws {
        // Mutable global Read lock blocks @sideEffects(State), allows @sideEffects(Pure) and @sideEffects(IO.Console).
        try await runAndAssert("""
        var GLOB: Array<Int> := [10, 20, 30]
        @sideEffects(Pure) fn pureHelper(x: Int) -> Int = x + 1
        @sideEffects(IO.Console, Blocking) fn logVal(x: Int) { println(x) }
        fn main() {
            let s := GLOB.slice(0, 2)
            logVal(pureHelper(s[0]))
        }
        """, expectedOutput: "11\n")

        await assertPointerError("""
        var GLOB: Array<Int> := [10, 20, 30]
        @sideEffects(Globals) fn mutateState() { GLOB.add(40) }
        fn main() {
            let s := GLOB.slice(0, 2)
            mutateState()
            println(s[0])
        }
        """)

        // Intermediate mutable view locking (`ms` locked when `sub := ms.mutSlice(...)`)
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var ms := nums.asMutSlice()
            var sub := ms.mutSlice(1, 3)
            ms.set(0, 99)
            sub.set(0, 77)
        }
        """)

        // Reassigning inner-scope view to outer-scope `var` view rejected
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
        """)

        // `invocation` lock inheritance blocks mutation while invocation is in scope
        await assertPointerError("""
        @sideEffects(Pure) fn sumSlice(s: local Slice<Int>) -> Int = s[0] + s[1]
        @sideEffects(IO.Console, Blocking)
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var inv := invocation sumSlice(nums.slice(0, 2))
            nums.add(4)
            println(execute(take inv))
        }
        """)

        // `@lifetime(arr)` missing `mut` for mutable return rejected
        await assertPointerError("""
        @lifetime(arr)
        fn badMut(arr: mut Array<Int>) -> local MutSlice<Int> {
            return arr.asMutSlice()
        }
        fn main() {}
        """)
    }

    // MARK: - Section 2: In-Place Element Borrows (`at`, `atMut`, `swap`)

    func testSection2AtAtMutSwapAndNonCopyableElements() async throws {
        try await runAndAssert("""
        @sideEffects(IO.Console, Blocking)
        object WorkItem {
            public var id: Int
            @sideEffects(IO.Console, Blocking)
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

        fn bumpGeneric<M: MutContiguous<Int>>(c: mut M, i: Int, j: Int) {
            let _ := c.atMut(i)
            c.swap(i, j)
        }

        @sideEffects(Contained)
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

            // Non-copyable single const ptr elements: zero copies & zero spurious deinit during swap/at/atMut
            {
                var jobs: Array<single const ptr WorkItem> := Array<single const ptr WorkItem>()
                var w1: single const ptr WorkItem := WorkItem(1)
                var w2: single const ptr WorkItem := WorkItem(2)
                jobs.add(take w1)
                jobs.add(take w2)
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

            // Synchronized objects in Array with value indexing and rvalue mutating calls
            var syncs: Array<sync mut ptr Counter> := [Counter(1), Counter(5)]
            syncs[0].inc()
            println(syncs[0].get())
            println(syncs[1].get())
        }
        """, expectedOutput: "21\n30\n10\n7\n5\n2\n1\n1\ndrop\n2\ndrop\n1\n2\n5\n")

        // Borrow-returning container APIs rejected on Array<sync mut ptr Counter>
        await assertPointerError("""
        @sideEffects(Contained)
        synchronized object Counter {
            var n: Int := 0
        }
        fn main() {
            let syncs: Array<sync mut ptr Counter> := [Counter()]
            let _ := syncs.at(0)
        }
        """)

        // Cannot `take` an element borrowed via `atMut`
        await assertPointerError("""
        object Box {
            public var v: Int
            fn init(v: Int) { self.v := v }
        }
        fn steal(take b: single const ptr Box) -> Int = b.v
        fn main() {
            var arr: Array<single const ptr Box> := Array<single const ptr Box>()
            var b: single const ptr Box := Box(7)
            arr.add(take b)
            let p := arr.atMut(0)
            println(steal(take p))
        }
        """)
    }

    // MARK: - Section 3: Disjoint Mutable Splitting (`splitAtMut` & `splitAt`)

    func testSection3SplitAtAndDisjointExclusivity() async throws {
        try await runAndAssert("""
        fn swapHalves(a: mut MutSlice<Int>, b: mut MutSlice<Int>) {
            let tmp := a[0]
            a.set(0, b[0])
            b.set(0, tmp)
        }

        fn sumPair(p: (local Slice<Int>, local Slice<Int>)) -> Int {
            return p.0[0] + p.1[0]
        }

        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4, 5, 6]
            {
                let (var left, var right) := nums.splitAtMut(3)
                swapHalves(mut left, mut right)
                left.set(1, right.get(1) * 10)
                {
                    let (var a, var b) := left.splitAtMut(2)
                    a.set(0, a[0] + 100)
                    right.set(2, right[2] + 50)
                }
            }
            println(nums)

            let (left, right) := nums.splitAt(3)
            println(left.count())
            println(right.count())
            println(sumPair((left, right)))
        }
        """, expectedOutput: "[104, 50, 3, 1, 5, 56]\n3\n3\n105\n")

        // Reject overlapping `pair.left` with `pair.left`
        await assertPointerError("""
        fn swapHalves(a: mut MutSlice<Int>, b: mut MutSlice<Int>) {
            a.set(0, b[0])
        }
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            let (var left, var right) := nums.splitAtMut(2)
            swapHalves(mut left, mut left)
        }
        """)

        // Reject direct container access while `pair` is live
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            let (left, right) := nums.splitAtMut(2)
            nums.add(5)
            println(left[0])
        }
        """)

        // Reject assigning inner-scope view to `pair.left`
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            let (var left, var right) := nums.splitAtMut(2)
            {
                var temp: Array<Int> := [9, 8]
                left := temp.mutSlice(0, 2)
            }
            println(left[0])
        }
        """)

        // Bounds traps for splitAt / splitAtMut
        await assertRuntimeTrap("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let (left, right) := nums.splitAt(4)
            println(left.count())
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
        fn findOrFallback(arr: Array<Item>, target: Int, fallback: view Item) -> view Item {
            for view item in arr {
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
                for view item in self.items {
                    total := total + item.val
                }
                return total
            }
            public mutating fn addToAll(delta: Int) {
                for mut item in self.items {
                    item.val := item.val + delta
                }
            }
        }

        fn makeItems() -> Array<Item> {
            return [Item(2), Item(4), Item(6)]
        }

        fn main() {
            var items: Array<Item> := [Item(10), Item(20), Item(30)]
            for mut it in items {
                it.val := it.val + 1
            }
            let fb := Item(999)
            println(findOrFallback(items, 21, fb).val)
            println(findOrFallback(items, 777, fb).val)

            var tempSum := 0
            for view x in makeItems() {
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
        """)

        // Reject mutating `ms` inside `for item in ms`
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.asMutSlice()
            for item in ms {
                ms.set(0, 1)
            }
        }
        """)

        // Reject structural duck typing on `for view` (object does NOT declare `implements Contiguous<Int>`)
        await assertPointerError("""
        object DuckList {
            public var vals: Array<Int>
            fn init(v: Array<Int>) { self.vals := v }
            fn count() -> Int = self.vals.count()
            @lifetime(self)
            fn at(index: Int) -> view Int = self.vals.at(index)
            @lifetime(self)
            fn asSlice() -> local Slice<Int> = self.vals.asSlice()
            @lifetime(self)
            fn splitAt(mid: Int) -> (local Slice<Int>, local Slice<Int>) = self.vals.splitAt(mid)
        }
        fn main() {
            let d := DuckList([1, 2])
            for view x in d {
                println(x)
            }
        }
        """)

        // Reject `for mut` on read-only slice
        await assertPointerError("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let s := nums.asSlice()
            for mut x in s {
                println(x)
            }
        }
        """)

        // Reject `for view` returning element of temporary array
        await assertPointerError("""
        fn makeArr() -> Array<Int> = [1, 2]
        @lifetime(arr)
        fn bad(arr: Array<Int>) -> view Int {
            for view x in makeArr() {
                return x
            }
            return arr.at(0)
        }
        fn main() {}
        """)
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
        fn bad(arr: mut Array<Int>) -> local MutSlice<Int> = arr.asMutSlice()
        fn main() {}
        """)

        // Reject `@lifetime(immortal)` returning borrow of local variable
        await assertPointerError("""
        @lifetime(immortal)
        fn bad() -> local StringSlice {
            let loc := "local"
            return std.string.asSlice(loc)
        }
        fn main() {}
        """)

        // Reject `@lifetime(immortal)` returning borrow of mutable `var` global
        await assertPointerError("""
        var MUT_GLOB: String := "mutable"
        @lifetime(immortal)
        @sideEffects(Globals)
        fn bad() -> local StringSlice = std.string.asSlice(MUT_GLOB)
        fn main() {}
        """)

        // Reject `@lifetime(immortal)` returning borrow of `let` global containing `single mut ptr`
        await assertPointerError("""
        object PtrBox {
            public let items: single mut ptr Array<Int>
            fn init(take items: single mut ptr Array<Int>) { self.items := take items }
        }
        fn makeBox() -> PtrBox {
            var a: single mut ptr Array<Int> := [1, 2]
            return PtrBox(take a)
        }
        let GLOB_BOX := makeBox()
        @lifetime(immortal)
        @sideEffects(Globals.Read)
        fn bad() -> local Slice<Int> = GLOB_BOX.items.asSlice()
        fn main() {}
        """)
    }

    // MARK: - Section 6: `reflect.isLocal` & `LiThreads` Integration

    func testSection6ReflectIsLocalAndThreads() async throws {
        try await runAndAssert("""
        @sideEffects(Contained)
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
                assert(reflect.isLocal(view Int) == true, "view Int")
                assert(reflect.isLocal(mut Int) == true, "mut Int")
                assert(reflect.isLocal(Slice<Int>) == true, "Slice<Int>")
                assert(reflect.isLocal(MutSlice<Int>) == true, "MutSlice<Int>")
                assert(reflect.isLocal(StringSlice) == true, "StringSlice")
                assert(reflect.isLocal((local Slice<Int>, Int)) == true, "local tuple")
                assert(reflect.isTuple((Int, String)) == true, "tuple")
                assert(reflect.tupleArity((Int, String)) == 2, "tuple arity")
                assert(reflect.isLocal(LocalPairView) == true, "LocalPairView")
                assert(reflect.isLocal(view (Int) -> Int) == true, "view closure")
                assert(reflect.isLocal(SliceAlias) == true, "SliceAlias")

                assert(reflect.isLocal(Int) == false, "Int")
                assert(reflect.isLocal(String) == false, "String")
                assert(reflect.isLocal(Array<Int>) == false, "Array<Int>")
                assert(reflect.isLocal(single const ptr Int) == false, "single const ptr Int")
                assert(reflect.isLocal(multiple const ptr Int) == false, "multiple const ptr Int")
                assert(reflect.isLocal(sync mut ptr SyncObj) == false, "sync mut ptr SyncObj")

                assert(reflect.kind(Slice<Int>) == "object", "Slice kind")
                assert(reflect.kind((Int, String)) == "tuple", "tuple kind")
            }
            println("ok")
        }
        """, expectedOutput: "ok\n")

        // Reject `LiThreads.launch` on invocation capturing a local view
        await assertCompileError("""
        open std.threads
        @sideEffects(Pure) fn readSlice(s: local Slice<Int>) -> Int = s[0]
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var inv := invocation readSlice(nums.asSlice())
            let t := launch(take inv)
            println(join(take t))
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
        """)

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

        // Reject `for view` over range
        await assertCompileError("""
        fn main() {
            let r := 0..<5
            for view i in r {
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
