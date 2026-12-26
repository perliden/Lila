import XCTest
@testable import LilaCompiler

final class LilaExternalIteratorsTests: LilaTestCase {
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
        if check == nil && substring == nil {
            return XCTFail(
                "assertCompileError requires a concrete error expectation",
                file: file,
                line: line
            )
        }
        do {
            _ = try await run(source)
            XCTFail("Expected compile error, but succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            XCTAssertNotNil(
                err.span,
                "Expected diagnostic span for '\(err.description)'",
                file: file,
                line: line
            )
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

    // MARK: - 1. Reject: Lifetimes, CursorLocks, Sync Boundary & Loops

    func testRejectOwningIterAndMissingLifetimeOnHelper() async {
        // Declaring @lifetime(copy self) on OwningIter.next() must fail mixed-field guard
        await assertCompileError("""
        local object OwningIter implements Iterator<view Int> {
            private var data: Array<Int>
            private var idx: Int := 0

            public fn init(data: Array<Int>) { self.data := data }

            @lifetime(copy self)
            public mutating fn next() -> Optional<view Int> {
                if self.idx >= self.data.count() { return None }
                let i := self.idx
                self.idx := self.idx + 1
                return Some(self.data.at(i))
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "@lifetime(copy self)")

        // Returning an element from a local OwningIter (@lifetime(mut self)) must fail
        await assertCompileError("""
        local object OwningIter implements Iterator<view Int> {
            private var data: Array<Int>
            private var idx: Int := 0

            public fn init(data: Array<Int>) { self.data := data }

            @lifetime(mut self)
            public mutating fn next() -> Optional<view Int> {
                if self.idx >= self.data.count() { return None }
                let i := self.idx
                self.idx := self.idx + 1
                return Some(self.data.at(i))
            }
        }

        @lifetime(arr)
        fn bad(arr: view Array<Int>) -> Optional<view Int> {
            var it := OwningIter(arr.clone())
            for item in it {
                return Some(item)
            }
            return None
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "does not live long enough")

        // Returning Optional<mut T> from a helper taking it: mut MutSliceIter<T> without @lifetime(copy it)/@lifetime(mut it)
        await assertCompileError("""
        fn badHelper(it: mut MutSliceIter<Int>) -> Optional<mut Int> {
            return it.next()
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "@lifetime")

        await assertCompileError("""
        @lifetime(copy it)
        fn badReadOnlyAnnotation(it: mut MutSliceIter<Int>) -> Optional<mut Int> {
            return it.next()
        }
        fn badHelper2(it: mut MutSliceIter<Int>) -> Optional<mut Int> {
            return badReadOnlyAnnotation(mut it)
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "@lifetime")

        // Actually verify explicit missing lifetime when returning from `for item in it`
        await assertCompileError("""
        fn badHelperLoop(it: mut MutSliceIter<Int>) -> Optional<mut Int> {
            for item in it {
                return Some(item)
            }
            return None
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "@lifetime")
    }

    func testRejectMutSliceIterAliasingAndCursorLocks() async {
        // let a := it.next(); let b := it.next() on MutSliceIter<T>
        await assertCompileError("""
        fn main() {
            var nums := [10, 20, 30]
            var it := nums.iterMut()
            let a := it.next()
            let b := it.next()
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusive mutable borrow")

        // Outer-var while cur.isSome() { cur := it.next() } on MutSliceIter<T>
        await assertCompileError("""
        fn main() {
            var nums := [10, 20, 30]
            var it := nums.iterMut()
            var cur := it.next()
            while cur.isSome() {
                cur := it.next()
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusive mutable borrow")

        // Writing to ms (ms.set / ms.atMut) while let it := ms.iter() is alive (Read cursorLock)
        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            var ms := nums.asMutSlice()
            let it := ms.iter()
            ms.set(0, 99)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "read-only borrow 'it'")

        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            var ms := nums.asMutSlice()
            var it := ms.iter()
            let elem := ms.atMut(0)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "read-only borrow 'it'")

        // Calling s.iterMut() on read-only Slice<T>
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            var s := nums.asSlice()
            let it := s.iterMut()
        }
        """, matching: { if case .undefinedMember = $0.kind { return true }; return false }, containing: "iterMut")

        // ms.set(0, 99) while element returned from @lifetime(copy ms) helper iterating var it := ms.iterMut() is still live
        await assertCompileError("""
        struct Box { val: Int }

        @lifetime(copy ms)
        fn findFirstPositive(ms: mut MutSlice<Box>) -> Optional<mut Box> {
            var it := ms.iterMut()
            for item in it {
                if item.val > 0 {
                    return Some(item)
                }
            }
            return None
        }

        fn main() {
            var arr := [Box(1), Box(2)]
            var ms := arr.asMutSlice()
            let found := findFirstPositive(mut ms)
            ms.set(0, Box(99))
            match found {
                Some(b) => println(b.val)
                None => {}
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusive mutable borrow 'found'")
    }

    func testRejectSyncMutPtrAndLocalFreeIterAndInvalidForForms() async {
        // iter / iterMut on containers directly or indirectly holding sync mut ptr Counter
        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var n: Int := 0
            public mutating fn inc() { self.n := self.n + 1 }
        }
        fn main() {
            var arr: Array<sync mut ptr Counter> := [Counter()]
            let it := arr.iter()
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "sync mut ptr")

        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var n: Int := 0
        }
        struct Err { code: Int }
        fn main() {
            var arr: Array<Result<sync mut ptr Counter, Err>> := [Ok(Counter())]
            let it := arr.iterMut()
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "sync mut ptr")

        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var n: Int := 0
        }
        fn main() {
            var arr: Array<sync mut ptr Counter> := [Counter()]
            let it := iter(arr)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "sync mut ptr")

        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var n: Int := 0
        }
        struct Err { code: Int }
        fn main() {
            var arr: Array<Result<sync mut ptr Counter, Err>> := [Ok(Counter())]
            let it := iterMut(mut arr)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "sync mut ptr")

        // Calling free generic iter(s) / iterMut(mut ms) on local Slice / MutSlice
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            let s := nums.asSlice()
            let it := iter(s)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "escapable-only")

        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            var ms := nums.asMutSlice()
            let it := iterMut(mut ms)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "escapable-only")

        // for view item in nums.iter() / for mut item in nums.iterMut()
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            for view item in nums.iter() {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "Contiguous<T>")

        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            for mut item in nums.iterMut() {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "MutContiguous<T>")

        // for var item in nums (non-Iterator)
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            for var item in nums {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "Iterator<Item>")

        // for var item in 0..<5 (range) and invalid modifier combinations
        await assertParseError("""
        fn main() {
            for var i in 0..<5 {
                println(i)
            }
        }
        """, containing: "for var")

        await assertParseError("""
        fn main() {
            let nums := [1, 2]
            for var view item in nums {
                println(item)
            }
        }
        """, containing: "cannot combine 'for var'")

        await assertParseError("""
        fn main() {
            let nums := [1, 2]
            for view var item in nums {
                println(item)
            }
        }
        """, containing: "cannot combine 'for var'")

        // for var item in nums.iter() / nums.iterMut() (bare view / mut Item)
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            for var item in nums.iter() {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "cannot bind bare borrow type")

        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            for var item in nums.iterMut() {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "cannot bind bare borrow type")

        // Ambiguity guard: structural count()/get(Int) + Iterator<Item>
        await assertCompileError("""
        object DualStructural implements Iterator<Int> {
            private var cur: Int := 0
            public fn count() -> Int { return 2 }
            public fn get(index: Int) -> Int { return index }
            public mutating fn next() -> Optional<Int> {
                if self.cur >= 2 { return None }
                let v := self.cur
                self.cur := self.cur + 1
                return Some(v)
            }
        }
        fn main() {
            var d := DualStructural()
            for item in d {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "ambiguous 'for' loop")

        // Ambiguity guard: Contiguous<T> + Iterator<Item>
        await assertCompileError("""
        @sideEffects(Contained)
        object DualContig implements Contiguous<Int>, Iterator<Int> {
            private var arr: Array<Int>
            private var cur: Int := 0
            public fn init(arr: Array<Int>) { self.arr := arr }
            @sideEffects(Pure)
            public fn count() -> Int { return self.arr.count() }
            @lifetime(self)
            @sideEffects(Pure)
            public fn asSlice() -> local Slice<Int> { return self.arr.asSlice() }
            @lifetime(self)
            @sideEffects(Pure)
            public fn at(index: Int) -> view Int { return self.arr.at(index) }
            @lifetime(self)
            @sideEffects(Pure)
            public fn splitAt(mid: Int) -> (local Slice<Int>, local Slice<Int>) { return self.arr.splitAt(mid) }
            public mutating fn next() -> Optional<Int> {
                if self.cur >= self.arr.count() { return None }
                let v := self.arr.get(self.cur)
                self.cur := self.cur + 1
                return Some(v)
            }
        }
        fn main() {
            var d := DualContig([1, 2])
            for item in d {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "ambiguous 'for' loop")

        // Immutable iterator variable in `for item in it`
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            let it := nums.iter()
            for item in it {
                println(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "immutable iterator")
    }

    func testRejectLoopBodyViolationsPureAndThreads() async {
        // Calling it.next() inside `for item in it`
        await assertCompileError("""
        fn main() {
            let nums := [1, 2, 3]
            var it := nums.iter()
            for item in it {
                let extra := it.next()
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusive mutable borrow")

        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            var it := nums.iterMut()
            for item in it {
                let extra := it.next()
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusive mutable borrow")

        // Updating outer var best: Optional<mut Int> inside for item in nums.iterMut()
        await assertCompileError("""
        fn main() {
            var nums := [1, 2, 3]
            var best: Optional<mut Int> := None
            for item in nums.iterMut() {
                best := Some(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusive local borrow depending on 'iterator'")

        // Updating outer var best: Optional<view Int> from temporary container
        await assertCompileError("""
        fn makeArr() -> Array<Int> { return [1, 2, 3] }
        fn main() {
            var best: Optional<view Int> := None
            for item in makeArr().iter() {
                best := Some(item)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "outer-scope")

        // Escaping or mutating backing container during for item in guardIter (Iterator<Guard<view Int>>)
        await assertCompileError("""
        @sideEffects(Contained)
        local object Guard<local? T> {
            private let target: view Int
            public fn init(target: view Int) { self.target := target }
            deinit {}
        }

        @sideEffects(IO.Console, Blocking)
        local object GuardIter implements Iterator<Guard<view Int>> {
            private let arr: local Slice<Int>
            private var idx: Int := 0

            public fn init(arr: local Slice<Int>) { self.arr := arr }

            @lifetime(copy self)
            @sideEffects(Contained)
            public mutating fn next() -> Optional<Guard<view Int>> {
                if self.idx >= self.arr.count() { return None }
                let i := self.idx
                self.idx := self.idx + 1
                return Some(Guard<view Int>(self.arr.at(i)))
            }
        }

        fn bad() -> Optional<Guard<view Int>> {
            var nums := [1, 2]
            var git := GuardIter(nums.asSlice())
            for g in git {
                return Some(g)
            }
            return None
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "@lifetime")

        await assertCompileError("""
        @sideEffects(Contained)
        local object Guard<local? T> {
            private let target: view Int
            public fn init(target: view Int) { self.target := target }
            deinit {}
        }

        @sideEffects(IO.Console, Blocking)
        local object GuardIter implements Iterator<Guard<view Int>> {
            private let arr: local Slice<Int>
            private var idx: Int := 0

            public fn init(arr: local Slice<Int>) { self.arr := arr }

            @lifetime(copy self)
            @sideEffects(Contained)
            public mutating fn next() -> Optional<Guard<view Int>> {
                if self.idx >= self.arr.count() { return None }
                let i := self.idx
                self.idx := self.idx + 1
                return Some(Guard<view Int>(self.arr.at(i)))
            }
        }

        fn main() {
            var nums := [1, 2]
            var git := GuardIter(nums.asSlice())
            for g in git {
                nums.set(0, 99)
            }
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "read-only borrow 'git'")

        // Iterator.next() and for item in nums.iter() inside @sideEffects(Pure)
        await assertCompileError("""
        @sideEffects(Pure)
        fn badPureNext(nums: Array<Int>) -> Int {
            var it := nums.iter()
            match it.next() {
                Some(x) => return x
                None => return 0
            }
        }
        fn main() {}
        """, matching: { if case .pureViolation = $0.kind { return true }; return false }, containing: "cannot call '@sideEffects(Contained)' method")

        await assertCompileError("""
        @sideEffects(Pure)
        fn badPureFor(nums: Array<Int>) -> Int {
            var sum := 0
            for x in nums.iter() {
                sum := sum + x
            }
            return sum
        }
        fn main() {}
        """, matching: { if case .pureViolation = $0.kind { return true }; return false }, containing: "cannot call '@sideEffects(Contained)' method")

        // std.threads.launch with SliceIter / MutSliceIter
        await assertCompileError("""
        open std.threads { launch }

        fn worker(it: local SliceIter<Int>) -> Int {
            return 0
        }

        fn main() {
            let nums := [1, 2]
            var it := nums.iter()
            let h := launch(invocation worker(it))
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "cannot cross threads")
    }

    func testRejectGlobalStateAndLevel1PureReadConditions() async {
        // State.Write / State helper inside for item in globalArr.iter()
        await assertCompileError("""
        var globalArr: Array<Int> := [1, 2, 3]
        var writeLog: Int := 0

        @sideEffects(Globals.Write)
        fn touchWrite() {
            writeLog := 1
        }

        @sideEffects(Globals)
        fn bad() {
            for x in globalArr.iter() {
                touchWrite()
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "globalArr")

        await assertCompileError("""
        var globalArr: Array<Int> := [1, 2, 3]

        @sideEffects(Globals)
        fn touchAll() {
            var tmp := 1
        }

        @sideEffects(Globals)
        fn bad() {
            for x in globalArr.iter() {
                touchAll()
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "globalArr")

        // State.Read / State.Write / State helper inside for item in globalArr.iterMut()
        await assertCompileError("""
        var globalArr: Array<Int> := [1, 2, 3]

        @sideEffects(Globals.Read)
        fn readGlobal() -> Int {
            return globalArr.count()
        }

        @sideEffects(Globals)
        fn bad() {
            for x in globalArr.iterMut() {
                let c := readGlobal()
            }
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "exclusively borrowed")

        // Pure-Read Condition: concrete it.next() inside if, else if, match guard, and RHS of and/or
        await assertCompileError("""
        fn main() {
            let nums := [1, 2]
            var it := nums.iter()
            if it.next().isSome() {
                println("yes")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "mutating method 'next'")

        await assertCompileError("""
        fn main() {
            let nums := [1, 2]
            var it := nums.iter()
            let flag := false
            if flag {
                println("a")
            } else if it.next().isSome() {
                println("b")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "else if")

        await assertCompileError("""
        fn main() {
            let nums := [1, 2]
            var it := nums.iter()
            let opt := Optional<Int>.Some(1)
            match opt {
                Some(v) if it.next().isSome() => println(v)
                _ => {}
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "match")

        await assertCompileError("""
        fn main() {
            let nums := [1, 2]
            var it := nums.iter()
            let ready := true
            while ready and it.next().isSome() {
                println("loop")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "'and'")

        // Pure-Read Condition: generic I: Iterator<Item> calling it.next() inside condition/RHS
        await assertCompileError("""
        fn badGenericCond<local? Item, I: Iterator<Item>>(it: mut I, ready: Bool) -> Bool {
            if ready or it.next().isSome() {
                return true
            }
            return false
        }
        fn main() {}
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "mutating method 'next'")

        // Pure-Read Condition: arr.iterMut() and iterMut(mut arr) in conditions
        await assertCompileError("""
        fn main() {
            var nums := [1, 2]
            if nums.iterMut().next().isSome() {
                println("bad")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "cannot call mutating method 'iterMut'")

        await assertCompileError("""
        fn main() {
            var nums := [1, 2]
            let ok := true
            if ok and iterMut(mut nums).next().isSome() {
                println("bad")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "cannot pass 'mut' argument")

        // Pure-Read Condition: passing MutSliceIter<Int> by value under Exclusive reborrow in condition
        await assertCompileError("""
        fn peekNonEmpty(it: local MutSliceIter<Int>) -> Bool {
            return true
        }
        fn main() {
            var nums := [1, 2]
            var it := nums.iterMut()
            if peekNonEmpty(it) {
                println("bad")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false }, containing: "mut")
    }

    // MARK: - 2. Accept: SliceIter, MutSliceIter, 3-Category Lowering, State, Pure-Read Conditions & Reflection

    func testAcceptSliceIterAndMutSliceReads() async throws {
        let out = try await run("""
        fn main() {
            let arr := [10, 20, 30]
            var it := arr.iter()
            let a := it.next()
            let b := it.next()
            match a {
                Some(x) => println(x)
                None => {}
            }
            match b {
                Some(y) => println(y)
                None => {}
            }

            let fa: FixedArray<Int, 2> := [40, 50]
            for x in fa.iter() {
                println(x)
            }

            var mutArr := [100, 200, 300]
            {
                var ms := mutArr.asMutSlice()
                {
                    let roIt := ms.iter()
                    let roIt2 := ms.iter()
                    println(ms.count())
                    println(ms.get(1))
                    println(ms.at(2))
                }
                ms.set(0, 999)
            }
            println(mutArr.get(0))
        }
        """)
        XCTAssertEqual(out, "10\n20\n40\n50\n3\n200\n300\n999\n")
    }

    func testAcceptManualWhileLoopsEarlyReturnAndOuterCapture() async throws {
        let out = try await run("""
        struct Box { val: Int }

        @lifetime(mut arr)
        fn findAndBumpLocalSlice(arr: mut Array<Box>) -> Optional<mut Box> {
            var ms := arr.asMutSlice()
            for item in ms.iterMut() {
                if item.val == 20 {
                    item.val := 25
                    return Some(item)
                }
            }
            return None
        }

        @lifetime(copy ms)
        fn findWithCopyMs(ms: mut MutSlice<Box>) -> Optional<mut Box> {
            var it := ms.iterMut()
            for item in it {
                if item.val == 30 {
                    return Some(item)
                }
            }
            return None
        }

        @lifetime(mut ms)
        fn findWithMutMs(ms: mut MutSlice<Box>) -> Optional<mut Box> {
            for item in ms.iterMut() {
                if item.val == 10 {
                    return Some(item)
                }
            }
            return None
        }

        @lifetime(nums)
        fn findMaxView(nums: view Array<Box>) -> Optional<view Box> {
            var best: Optional<view Box> := None
            for item in nums.iter() {
                var replace := false
                match best {
                    None => { replace := true }
                    Some(cur) => {
                        if item.val > cur.val {
                            replace := true
                        }
                    }
                }
                if replace {
                    best := Some(item)
                }
            }
            return best
        }

        fn main() {
            // Manual while loop + match it.next() with guard
            var boxes := [Box(10), Box(20), Box(30)]
            {
                var it := boxes.iterMut()
                while true {
                    match it.next() {
                        Some(x) if x.val > 15 => {
                            x.val := x.val + 1
                        }
                        Some(_) => {}
                        None => { break }
                    }
                }
            }
            println(boxes.get(0).val)
            println(boxes.get(1).val)
            println(boxes.get(2).val)

            // Reset & test early returns
            var boxes2 := [Box(10), Box(20), Box(30)]
            match findAndBumpLocalSlice(mut boxes2) {
                Some(b) => println(b.val)
                None => {}
            }
            println(boxes2.get(1).val)

            {
                var ms := boxes2.asMutSlice()
                match findWithCopyMs(mut ms) {
                    Some(b) => { b.val := 35 }
                    None => {}
                }
            }
            {
                var ms := boxes2.asMutSlice()
                match findWithMutMs(mut ms) {
                    Some(b) => { b.val := 15 }
                    None => {}
                }
            }
            match findMaxView(boxes2) {
                Some(b) => println(b.val)
                None => {}
            }

            // Top-level while it.next().isSome() on SliceIter
            let ro := [1, 2, 3]
            var roIt := ro.iter()
            var steps := 0
            while roIt.next().isSome() {
                steps := steps + 1
            }
            println(steps)
        }
        """)
        XCTAssertEqual(out, "10\n21\n31\n25\n25\n35\n3\n")
    }

    func testAcceptPointersForVarAndThreeCategoryPayloads() async throws {
        let out = try await run("""
        object WorkItem {
            public var weight: Int
            public fn init(weight: Int) { self.weight := weight }
        }

        object Doc {
            public let title: String
            public fn init(title: String) { self.title := title }
        }

        local object ChunksMutIter implements Iterator<local MutSlice<Int>> {
            private var backing: local MutSlice<Int>
            private var done: Bool := false

            public fn init(backing: local MutSlice<Int>) { self.backing := backing }

            @lifetime(copy self)
            public mutating fn next() -> Optional<local MutSlice<Int>> {
                if self.done { return None }
                self.done := true
                return Some(self.backing.asMutSlice())
            }
        }

        local object SlicesIter implements Iterator<local Slice<Int>> {
            private let backing: local Slice<Int>
            private var done: Bool := false

            public fn init(backing: local Slice<Int>) { self.backing := backing }

            @lifetime(copy self)
            public mutating fn next() -> Optional<local Slice<Int>> {
                if self.done { return None }
                self.done := true
                return Some(self.backing.asSlice())
            }
        }

        object OwningPtrIter implements Iterator<single const ptr WorkItem> {
            private var first: Optional<single const ptr WorkItem>
            private var second: Optional<single const ptr WorkItem>

            public fn init(take a: single const ptr WorkItem, take b: single const ptr WorkItem) {
                self.first := Some(take a)
                self.second := Some(take b)
            }

            public mutating fn next() -> Optional<single const ptr WorkItem> {
                if self.first.isSome() {
                    return take self.first
                }
                return take self.second
            }
        }

        object DualForVar implements Iterator<Int> {
            private var cur: Int := 0
            public fn count() -> Int { return 2 }
            public fn get(index: Int) -> Int { return index + 10 }
            public mutating fn next() -> Optional<Int> {
                if self.cur >= 2 { return None }
                let v := self.cur + 1
                self.cur := self.cur + 1
                return Some(v)
            }
        }

        struct Box { val: Int }

        fn sumWithIterParam(it: mut MutSliceIter<Box>) -> Int {
            var total := 0
            for item in it {
                item.val := item.val + 1
                total := total + item.val
            }
            return total
        }

        fn main() {
            // Array<single const ptr WorkItem> and Array<multiple const ptr Doc>
            var works: Array<single mut ptr WorkItem> := [WorkItem(3), WorkItem(4)]
            for w in works.iterMut() {
                w.weight := w.weight * 10
            }
            for w in works.iter() {
                println(w.weight)
            }

            let d1: single mut ptr Doc := Doc("alpha")
            let d2: single mut ptr Doc := Doc("beta")
            let docs: Array<multiple const ptr Doc> := [take d1, take d2]
            for d in docs.iter() {
                println(d.title)
            }

            // for var chunk in chunksMutIter (local MutSlice<Int>)
            var nums := [1, 2]
            {
                var chunks := ChunksMutIter(nums.asMutSlice())
                for var chunk in chunks {
                    chunk.set(0, 99)
                }
            }
            println(nums.get(0))

            // for var s in slicesIter (local Slice<Int>)
            var sit := SlicesIter(nums.asSlice())
            for var s in sit {
                println(s.get(0))
                s := emptySlice<Int>()
                println(s.count())
            }

            // for var item in dualImpl (settled choice: for var unambiguously picks Iterator)
            var d := DualForVar()
            var dSum := 0
            for var item in d {
                item := item * 10
                dSum := dSum + item
            }
            println(dSum)

            // for item in it with `it: mut MutSliceIter<Box>` parameter (settled choice)
            var pNums := [Box(1), Box(2), Box(3)]
            {
                var pIt := pNums.iterMut()
                println(sumWithIterParam(mut pIt))
            }
            println(pNums.get(2).val)

            // for item in owningPtrIter consuming Iterator<single const ptr WorkItem>
            var kept := Array<single const ptr WorkItem>()
            let p1: single const ptr WorkItem := WorkItem(55)
            let p2: single const ptr WorkItem := WorkItem(66)
            var ownIt := OwningPtrIter(take p1, take p2)
            for item in ownIt {
                if item.weight == 55 {
                    kept.add(take item)
                }
            }
            println(kept.count())
            println(kept.at(0).weight)
        }
        """)
        XCTAssertEqual(out, "30\n40\nalpha\nbeta\n99\n99\n0\n30\n9\n4\n1\n55\n")
    }

    func testAcceptGuardDeinitBeforeUnlockGlobalStateCustomContiguousAndReflect() async throws {
        let out = try await run("""
        var globalArr: Array<Box> := [Box(4), Box(5), Box(6)]

        @sideEffects(Globals.Read)
        fn readGlobalCount() -> Int {
            return globalArr.count()
        }

        @sideEffects(Globals.Read)
        fn sumGlobalWithReadHelper() -> Int {
            var total := 0
            for item in globalArr.iter() {
                total := total + item.val + readGlobalCount()
            }
            return total
        }

        @sideEffects(IO.Console, Blocking)
        object Guard<local? T> {
            private let target: T

            @sideEffects(Contained)
            public fn init(target: T) {
                self.target := target
            }

            deinit {
                // Reading self.target proves Guard.deinit runs BEFORE borrow unlock
                println(self.target)
            }
        }

        @sideEffects(IO.Console, Blocking)
        local object GuardIter implements Iterator<Guard<view Int>> {
            private let slice: local Slice<Int>
            private var idx: Int := 0

            public fn init(slice: local Slice<Int>) { self.slice := slice }

            @lifetime(copy self)
            @sideEffects(Contained)
            public mutating fn next() -> Optional<Guard<view Int>> {
                if self.idx >= self.slice.count() { return None }
                let i := self.idx
                self.idx := self.idx + 1
                return Some(Guard<view Int>(self.slice.at(i)))
            }
        }

        @sideEffects(IO.Console, Blocking)
        fn testGuardEarlyReturn(nums: view Array<Int>) -> Int {
            var git := GuardIter(nums.asSlice())
            for g in git {
                if true {
                    return 77
                }
            }
            return 0
        }

        struct Box { val: Int }

        @sideEffects(Contained)
        object CustomBox implements MutContiguous<Box> {
            private var data: Array<Box>
            public fn init(data: Array<Box>) { self.data := data }
            @sideEffects(Pure)
            public fn count() -> Int { return self.data.count() }
            @lifetime(self)
            @sideEffects(Pure)
            public fn asSlice() -> local Slice<Box> { return self.data.asSlice() }
            @lifetime(self)
            @sideEffects(Pure)
            public fn at(index: Int) -> view Box { return self.data.at(index) }
            @lifetime(self)
            @sideEffects(Pure)
            public fn splitAt(mid: Int) -> (local Slice<Box>, local Slice<Box>) { return self.data.splitAt(mid) }
            @lifetime(mut self)
            public mutating fn asMutSlice() -> local MutSlice<Box> { return self.data.asMutSlice() }
            @lifetime(mut self)
            public mutating fn atMut(index: Int) -> mut Box { return self.data.atMut(index) }
            public mutating fn swap(i: Int, j: Int) { self.data.swap(i, j) }
            @lifetime(mut self)
            public mutating fn splitAtMut(mid: Int) -> (local MutSlice<Box>, local MutSlice<Box>) { return self.data.splitAtMut(mid) }
        }

        comptime {
            if not reflect.isLocal(SliceIter<Int>) or not reflect.isLocal(MutSliceIter<Int>) {
                compileError("SliceIter and MutSliceIter must be local")
            }
            if reflect.isEscapable(SliceIter<Int>) or reflect.isEscapable(MutSliceIter<Int>) {
                compileError("SliceIter and MutSliceIter must not be Escapable")
            }
            if not reflect.isNoDeinit(SliceIter<Int>) or not reflect.isNoDeinit(MutSliceIter<Int>) {
                compileError("SliceIter and MutSliceIter must satisfy NoDeinit")
            }
            if reflect.hasDeinit(SliceIter<Int>) or reflect.hasDeinit(MutSliceIter<Int>) {
                compileError("SliceIter and MutSliceIter must report hasDeinit == false")
            }
            if not reflect.isCopyable(SliceIter<Int>) {
                compileError("SliceIter must be Copyable")
            }
            if reflect.isCopyable(MutSliceIter<Int>) {
                compileError("MutSliceIter must not be Copyable")
            }
            if reflect.isFrozen(SliceIter<Int>) or reflect.isFrozen(MutSliceIter<Int>) {
                compileError("SliceIter and MutSliceIter must not be Frozen")
            }
            if reflect.kind(SliceIter<Int>) != "object" or reflect.kind(MutSliceIter<Int>) != "object" {
                compileError("kind mismatch")
            }
            if reflect.pointerAccess(SliceIter<Int>) != ReflectPointerAccess.NotAPointer or reflect.pointerAccess(MutSliceIter<Int>) != ReflectPointerAccess.NotAPointer {
                compileError("pointerAccess mismatch")
            }
        }

        @sideEffects(Globals, IO.Console, Blocking)
        fn main() {
            println(sumGlobalWithReadHelper())

            // Guard.deinit across normal exit, continue, break, and early return
            var nums := [10, 20, 30, 40]
            {
                var git := GuardIter(nums.asSlice())
                var step := 0
                for var g in git {
                    step := step + 1
                    if step == 1 {
                        continue
                    }
                    if step == 3 {
                        break
                    }
                }
            }
            nums.set(0, 11)
            println(testGuardEarlyReturn(nums))

            // Free generic iter / iterMut on custom escapable Contiguous / MutContiguous
            var cb := CustomBox([Box(1), Box(2), Box(3)])
            for x in iterMut(mut cb) {
                x.val := x.val + 10
            }
            var sum := 0
            for x in iter(cb) {
                sum := sum + x.val
            }
            println(sum)
        }
        """)
        XCTAssertEqual(out, "24\n10\n20\n30\n11\n77\n36\n")
    }

    func testAcceptWhereInferenceWithForVar() async throws {
        let out = try await run("""
        fn sumValues(arr: Array<Int>) -> Int {
            return helper(arr)
        } where {
            fn helper(xs) {
                var total := 0
                for var v in makeIter(xs) {
                    v := v + 1
                    total := total + v
                }
                return total
            }
        }

        object ValIter implements Iterator<Int> {
            private let data: Array<Int>
            private var i: Int := 0
            public fn init(data: Array<Int>) { self.data := data }
            public mutating fn next() -> Optional<Int> {
                if self.i >= self.data.count() { return None }
                let val := self.data.get(self.i)
                self.i := self.i + 1
                return Some(val)
            }
        }

        fn makeIter(data: Array<Int>) -> ValIter {
            return ValIter(data)
        }

        fn main() {
            println(sumValues([3, 4, 5]))
        }
        """)
        XCTAssertEqual(out, "15\n")
    }
}
