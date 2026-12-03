import XCTest
@testable import LilaCompiler

final class LilaUpwardsBorrowTests: XCTestCase {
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

    // MARK: - 1. Phase 1: Scoped Callback Slicing (withSlice / withMutSlice)

    func testPhase1ArrayAndFixedArrayWithSliceAndWithMutSlice() async throws {
        try await runAndAssert("""
        fn main() {
            var nums: Array<Int> := [10, 20, 30, 40, 50]
            let total := nums.withSlice(1, 4, @pure fn (win) -> Int {
                var s := 0
                let sub := win.subslice(1, 3)
                var i := 0
                while i < win.count() {
                    s := s + win[i]
                    i := i + 1
                }
                var extra := 0
                if win.isEmpty() {
                    extra := 100
                }
                return s + sub.get(0) + extra
            })
            println(total)

            let _: Int := nums.withMutSlice(1, 4, fn (var win) -> Int {
                var i := 0
                while i < win.count() {
                    win[i] := win[i] * 2
                    i := i + 1
                }
                win.set(0, win.get(0) + 1)
                return 0
            })
            println(nums[0])
            println(nums[1])
            println(nums[2])
            println(nums[3])
            println(nums[4])

            var fixed: FixedArray<Int, 4> := [1, 2, 3, 4]
            let fSum := fixed.withSlice(1, 3, @pure fn (win) -> Int = win[0] + win[1])
            println(fSum)
            let _: Int := fixed.withMutSlice(0, 2, fn (var win) -> Int {
                win[0] := 99
                return 0
            })
            println(fixed[0])
        }
        """, expectedOutput: "120\n10\n41\n60\n80\n50\n5\n99\n")
    }

    func testPhase1WithSliceNegativeCases() async {
        // 1. Returning a slice from withSlice triggers LP005
        await assertPointerError("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let bad := nums.withSlice(0, 2, @pure fn (win) = win)
            println(bad.count())
        }
        """, code: .LP005)

        // 2. Returning a mutable slice from withMutSlice triggers LP005
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            let bad := nums.withMutSlice(0, 2, fn (var win) = win)
        }
        """, code: .LP005)

        // 3. Capturing a slice into an escaping closure triggers LP008 (non-local closure cannot capture local)
        await assertCompileError("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            var escaped := @pure fn () -> Int = 0
            let _ := nums.withSlice(0, 2, fn (win) -> Int {
                let f := @pure fn [win] () -> Int = win.count()
                escaped := f
                return 0
            })
            println(escaped())
        }
        """)

        // 4. Calling withSlice while exclusively borrowed and withMutSlice while read-locked trigger LP007
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.asMutSlice()
            let _ := nums.withSlice(0, 2, @pure fn (win) -> Int = win.count())
            ms[0] := 1
        }
        """, code: .LP007)

        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            let s := nums.asSlice()
            let _ := nums.withMutSlice(0, 2, fn (var win) -> Int = 0)
            println(s[0])
        }
        """, code: .LP007)

        // 5. Capturing / reading backing container inside withMutSlice triggers LP007
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            let _ := nums.withMutSlice(0, 2, fn [nums] (var win) -> Int {
                return win[0] + nums[0]
            })
        }
        """, code: .LP007)

        // 6. Moving borrowed container inside callback via takes triggers LP007
        await assertPointerError("""
        fn consume(takes s: single mut ptr Array<Int>) {}
        fn main() {
            var s: single mut ptr Array<Int> := [1, 2, 3]
            let _ := s.withSlice(0, 2, fn [takes s] (win) -> Int {
                consume(takes s)
                return win.count()
            })
        }
        """, code: .LP007)

        // 7. withMutSlice on immutable `let` array is rejected
        await assertCompileError("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let _ := nums.withMutSlice(0, 2, fn (var win) -> Int = 0)
        }
        """)
    }

    // MARK: - 2. Phase 2: Slice<T>, MutSlice<T>, Contiguous<T>, StringSlice

    func testPhase2SliceAndMutSliceArrayAndFixedArray() async throws {
        try await runAndAssert("""
        fn sumSlice(s: local Slice<Int>) -> Int {
            var total := 0
            var i := 0
            while i < s.count() {
                total := total + s[i]
                i := i + 1
            }
            return total
        }

        fn scaleInPlace(var data: local MutSlice<Int>, factor: Int) {
            var i := 0
            while i < data.count() {
                data[i] := data[i] * factor
                i := i + 1
            }
        }

        fn main() {
            var nums: Array<Int> := [10, 20, 30, 40, 50]
            {
                let win := nums.slice(1, 4)
                let copyWin := win
                let sub := win.subslice(1, 3)
                println(sumSlice(win))
                println(sumSlice(copyWin))
                println(sumSlice(sub))
                let arr := sub.toArray()
                println(arr.count())
                println(arr[0])
                let full := nums.asSlice()
                println(full.count())
            }

            {
                var win := nums.mutSlice(1, 4)
                scaleInPlace(win, 2)
                win.set(0, win[0] + 5)
                {
                    var sub := win.mutSubslice(1, 3)
                    sub.set(0, 999)
                }
                let ro := win.subslice(0, 2)
                println(ro[0])
                println(ro[1])
                let copied := win.toArray()
                println(copied.count())
            }
            nums.add(60)
            println(nums[1])
            println(nums[2])
            println(nums[3])
            println(nums.count())

            var fixed: FixedArray<Int, 4> := [2, 4, 6, 8]
            {
                let fw := fixed.asSlice()
                println(sumSlice(fw.subslice(1, 3)))
            }
            {
                var fm := fixed.asMutSlice()
                scaleInPlace(fm, 10)
            }
            println(fixed[0])
            println(fixed[3])
        }
        """, expectedOutput: "90\n90\n70\n2\n30\n5\n45\n999\n3\n45\n999\n80\n6\n10\n20\n80\n")
    }

    func testPhase2ContiguousAndMutContiguousGenerics() async throws {
        try await runAndAssert("""
        fn sumFirstTwo<C: Contiguous<Int>>(c: C) -> Int {
            let s := c.asSlice()
            return s[0] + s[1]
        }

        fn doubleFirstTwo<C: MutContiguous<Int>>(c: local mut ptr C) {
            var ms := c.asMutSlice()
            ms[0] := ms[0] * 2
            ms[1] := ms[1] * 2
        }

        fn main() {
            var dynArr: Array<Int> := [3, 5, 7]
            var fixArr: FixedArray<Int, 4> := [10, 20, 30, 40]
            println(sumFirstTwo<Array<Int>>(dynArr))
            println(sumFirstTwo<FixedArray<Int, 4>>(fixArr))

            doubleFirstTwo<Array<Int>>(mut dynArr)
            doubleFirstTwo<FixedArray<Int, 4>>(mut fixArr)
            println(dynArr[0])
            println(dynArr[1])
            println(fixArr[0])
            println(fixArr[1])
        }
        """, expectedOutput: "8\n30\n6\n10\n20\n40\n")
    }

    func testPhase2StringSliceASCIIAndUTF8() async throws {
        try await runAndAssert("""
        open std.string

        fn main() {
            var s := "hello world"
            {
                let full := asSlice(s)
                println(full.byteCount())
                println(full.isEmpty())
                let sub := full.subslice(0, 5)
                println(sub.toString())
                let empty := sliceBytes(s, 3, 3)
                println(empty.isEmpty())
            }
            s := "café🚀ok"
            let uFull := asSlice(s)
            // "caf" (3) + "é" (2) = 5 bytes; "🚀" = 4 bytes (5..9); "ok" = 2 bytes (9..11)
            println(uFull.byteCount())
            let cafe := sliceBytes(s, 0, 5)
            println(cafe.toString())
            let rocket := uFull.subslice(5, 9)
            println(rocket.toString())
            let tail := sliceBytes(s, 9, 11)
            println(tail.toString())
        }
        """, expectedOutput: "11\nfalse\nhello\ntrue\n11\ncafé\n🚀\nok\n")
    }

    // MARK: - 3. @lifetime(...) Contracts, local composites, isolated fields, lexical unlock

    func testLifetimeContractsLocalCompositesAndIsolatedFields() async throws {
        try await runAndAssert("""
        local struct SpanPair {
            left: local Slice<Int>
            right: local Slice<Int>
        }

        local object ArrayWindowHolder {
            isolated let buf: local Slice<Int>

            public fn init(buf: local Slice<Int>) {
                self.buf := buf
            }

            @lifetime(self)
            public fn inner() -> local Slice<Int> {
                return self.buf
            }
        }

        object Matrix {
            isolated var rows: Array<Int>

            public fn init() {
                self.rows := [100, 200, 300]
            }

            @lifetime(self)
            public fn rowView(start: Int, end: Int) -> local Slice<Int> {
                return self.rows.slice(start, end)
            }

            public mutating fn push(v: Int) {
                self.rows.add(v)
            }
        }

        @lifetime(xs)
        fn middleSlice(xs: local ptr Array<Int>) -> local Slice<Int> {
            return xs.slice(1, xs.count() - 1)
        }

        @lifetime(mut xs)
        fn middleMutSlice(xs: local mut ptr Array<Int>) -> local MutSlice<Int> {
            return xs.mutSlice(1, xs.count() - 1)
        }

        @lifetime(a, b)
        fn pickSlice(a: local ptr Array<Int>, b: local ptr Array<Int>, chooseA: Bool) -> local Slice<Int> {
            if chooseA {
                return a.asSlice()
            }
            return b.asSlice()
        }

        fn main() {
            var nums: Array<Int> := [10, 20, 30, 40, 50]
            {
                let mid := middleSlice(nums)
                println(mid[0])
                let nested := mid.subslice(1, 3)
                println(nested[0])
                let pair := SpanPair(left: nums.slice(0, 2), right: mid)
                println(pair.left[0] + pair.right[2])
                let holder := ArrayWindowHolder(buf: mid)
                let inner := holder.inner()
                println(inner[1])
            }
            {
                var mutMid := middleMutSlice(mut nums)
                mutMid[0] := 222
            }
            nums.add(60)
            println(nums[1])
            println(nums[5])

            var a: Array<Int> := [1, 2]
            var b: Array<Int> := [8, 9]
            {
                let chosen := pickSlice(a, b, false)
                println(chosen[0])
            }
            a.add(3)
            b.add(10)
            println(a.count() + b.count())

            var m := Matrix()
            {
                let v := m.rowView(0, 2)
                println(v[0] + v[1])
            }
            m.push(400)
            println(m.rowView(3, 4)[0])
        }
        """, expectedOutput: "20\n30\n50\n30\n222\n60\n8\n6\n300\n400\n")
    }

    // MARK: - 4. Compile-Time Diagnostic Rejections (LP003, LP004, LP005, LP007, LP008, LP011)

    func testLP003Errors() async {
        // Mutating through read-only local ptr inside local struct triggers LP003
        await assertPointerError("""
        struct Box { v: Int }
        local struct BoxView {
            p: local ptr Box
        }
        fn inspect(view: local BoxView) {
            view.p.v := 99
        }
        fn main() {
            let b := Box(v: 1)
            inspect(BoxView(p: b))
        }
        """, code: .LP003)

        // Mutating through read-only Slice
        await assertCompileError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            let s := nums.asSlice()
            s.set(0, 99)
        }
        """)
    }

    func testLP004Errors() async {
        // @lifetime(mut param) when param is immutable / read-only
        await assertPointerError("""
        @lifetime(mut xs)
        fn bad(xs: local ptr Array<Int>) -> local Slice<Int> {
            return xs.asSlice()
        }
        fn main() {}
        """, code: .LP004)

        // @lifetime(self) instead of @lifetime(mut self) returning MutSlice
        await assertPointerError("""
        object Buf {
            isolated var arr: Array<Int>
            public fn init() { self.arr := [1, 2, 3] }
            @lifetime(self)
            public mutating fn view() -> local MutSlice<Int> {
                return self.arr.asMutSlice()
            }
        }
        fn main() {}
        """, code: .LP004)

        // @lifetime(param) instead of @lifetime(mut param) returning MutSlice
        await assertPointerError("""
        @lifetime(xs)
        fn badMut(xs: local mut ptr Array<Int>) -> local MutSlice<Int> {
            return xs.asMutSlice()
        }
        fn main() {}
        """, code: .LP004)
    }

    func testLP005Errors() async {
        // 1. Missing @lifetime on free function returning local view
        await assertPointerError("""
        fn missingLifetime(xs: local ptr Array<Int>) -> local Slice<Int> {
            return xs.asSlice()
        }
        fn main() {}
        """, code: .LP005)

        // 2. Returning view backed by function-local variable
        await assertPointerError("""
        @lifetime(xs)
        fn dangling(xs: local ptr Array<Int>) -> local Slice<Int> {
            let localArr: Array<Int> := [1, 2, 3]
            return localArr.asSlice()
        }
        fn main() {}
        """, code: .LP005)

        // 3. Returning view derived from unlisted parameter
        await assertPointerError("""
        @lifetime(a)
        fn wrongSource(a: local ptr Array<Int>, b: local ptr Array<Int>) -> local Slice<Int> {
            return b.asSlice()
        }
        fn main() {}
        """, code: .LP005)

        // 4. Storing local view in a global variable
        await assertPointerError("""
        let backing: Array<Int> := [1, 2, 3]
        let escaped: local Slice<Int> := backing.asSlice()
        fn main() {}
        """, code: .LP005)
    }

    func testLP007BorrowLockConflicts() async {
        // 1. Mutating container while read-locked by Slice
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            let s := nums.asSlice()
            nums.add(4)
            println(s[0])
        }
        """, code: .LP007)

        // 2. Mutating container while read-locked by StringSlice
        await assertPointerError("""
        open std.string
        fn main() {
            var text := "hello"
            let ss := asSlice(text)
            text := "world"
            println(ss.toString())
        }
        """, code: .LP007)

        // 3. Reading container while exclusively locked by MutSlice
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.asMutSlice()
            println(nums[0])
            ms[0] := 10
        }
        """, code: .LP007)

        // 4. Mutating container while exclusively locked by MutSlice
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.asMutSlice()
            nums.clear()
            ms[0] := 10
        }
        """, code: .LP007)

        // 5. Mutating either parameter locked by multi-parameter @lifetime(a, b)
        await assertPointerError("""
        @lifetime(a, b)
        fn pick(a: local ptr Array<Int>, b: local ptr Array<Int>, flag: Bool) -> local Slice<Int> {
            if flag {
                return a.asSlice()
            }
            return b.asSlice()
        }
        fn main() {
            var a: Array<Int> := [1, 2]
            var b: Array<Int> := [3, 4]
            let chosen := pick(a, b, true)
            b.add(5)
            println(chosen[0])
        }
        """, code: .LP007)

        // 6. Moving container via takes while read-locked by Slice
        await assertPointerError("""
        fn dropArr(takes p: single mut ptr Array<Int>) {}
        fn main() {
            var p: single mut ptr Array<Int> := [1, 2, 3]
            let s := p.asSlice()
            dropArr(takes p)
            println(s[0])
        }
        """, code: .LP007)

        // 7. Two overlapping mutSlices on same container
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var m1 := nums.mutSlice(0, 2)
            var m2 := nums.mutSlice(2, 4)
            m1[0] := 10
            m2[0] := 20
        }
        """, code: .LP007)

        // 8. Transitive lock via subslice keeps root container locked
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            let s := nums.asSlice()
            let sub := s.subslice(1, 3)
            nums.add(5)
            println(sub[0])
        }
        """, code: .LP007)
    }

    func testLP008AndLP011Errors() async {
        // 1. Escaping closure capturing local Slice -> LP005 / LP008
        await assertCompileError("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let s := nums.asSlice()
            let f := @pure fn [s] () -> Int = s.count()
            println(f())
        }
        """)

        // 2. Non-local struct cannot contain local composite field -> LP005 / LP008
        await assertCompileError("""
        struct BadWrapper {
            s: local Slice<Int>
        }
        fn main() {}
        """)

        // 3. Copying non-copyable MutSlice triggers LP011
        await assertPointerError("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var m1 := nums.asMutSlice()
            var m2 := m1
            m2[0] := 5
        }
        """, code: .LP011)
    }

    // MARK: - 5. Runtime Traps (Bounds and UTF-8 Scalar Boundary Checks)

    func testRuntimeBoundsAndUTF8Traps() async {
        // 1. Array.slice out of bounds
        await assertRuntimeTrap("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let s := nums.slice(1, 5)
            println(s.count())
        }
        """, containing: "out of bounds")

        // 2. FixedArray.slice out of bounds
        await assertRuntimeTrap("""
        fn main() {
            let nums: FixedArray<Int, 3> := [1, 2, 3]
            let s := nums.slice(-1, 2)
            println(s.count())
        }
        """, containing: "out of bounds")

        // 3. Slice.get out of bounds
        await assertRuntimeTrap("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3]
            let s := nums.slice(1, 3)
            println(s[2])
        }
        """, containing: "out of bounds")

        // 4. Slice.subslice out of bounds
        await assertRuntimeTrap("""
        fn main() {
            let nums: Array<Int> := [1, 2, 3, 4]
            let s := nums.slice(1, 3)
            let bad := s.subslice(0, 3)
            println(bad.count())
        }
        """, containing: "out of bounds")

        // 5. MutSlice.set out of bounds
        await assertRuntimeTrap("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.mutSlice(0, 2)
            ms.set(2, 99)
        }
        """, containing: "out of bounds")

        // 6. MutSlice.mutSubslice out of bounds
        await assertRuntimeTrap("""
        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            var ms := nums.mutSlice(0, 2)
            var bad := ms.mutSubslice(1, 5)
            bad[0] := 1
        }
        """, containing: "out of bounds")

        // 7. StringSlice splitting a multi-byte UTF-8 scalar boundary ("é" is bytes 3..5)
        await assertRuntimeTrap("""
        open std.string
        fn main() {
            let s := "café"
            let bad := sliceBytes(s, 0, 4)
            println(bad.toString())
        }
        """, containing: "UTF-8")

        // 8. StringSlice.subslice splitting emoji UTF-8 boundary ("🚀" is bytes 0..4)
        await assertRuntimeTrap("""
        open std.string
        fn main() {
            let s := "🚀ok"
            let full := asSlice(s)
            let bad := full.subslice(1, 4)
            println(bad.toString())
        }
        """, containing: "UTF-8")

        // 9. StringSlice out-of-range byte offsets
        await assertRuntimeTrap("""
        open std.string
        fn main() {
            let s := "abc"
            let bad := sliceBytes(s, 0, 10)
            println(bad.toString())
        }
        """, containing: "out of bounds")
    }
}
