import XCTest
@testable import LilaCompiler

final class LilaStandardLibraryTests: XCTestCase {
    private func runBothBackends(
        _ source: String,
        expectedOutput: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for backend in [LilaExecutionBackend.vm, LilaExecutionBackend.treeWalk] {
            let out = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: backend)
            XCTAssertEqual(out, expectedOutput, "Backend \(backend.rawValue) mismatch", file: file, line: line)
        }
    }

    private func assertCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await LilaInterpreter.runAndCaptureOutput(source: source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    compileError.description.contains(substring),
                    "Expected '\(compileError.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertRuntimeTrapBothBackends(
        _ source: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for backend in [LilaExecutionBackend.vm, LilaExecutionBackend.treeWalk] {
            await assertThrowsAsync(
                try await LilaInterpreter.runAndCaptureOutput(source: source, backend: backend),
                file: file,
                line: line
            ) { error in
                guard let runtimeError = error as? LilaRuntimeError else {
                    XCTFail("Expected LilaRuntimeError on \(backend.rawValue), got \(error)", file: file, line: line)
                    return
                }
                XCTAssertTrue(
                    runtimeError.description.contains(substring),
                    "Expected '\(runtimeError.description)' to contain '\(substring)' on \(backend.rawValue)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. std.assert, std.optional, std.result, std.cmp

    func testAssertOptionalResultAndCmp() async throws {
        let source = """
        open std.optional as opt
        open std.result as res
        open std.cmp as cmp

        @pure
        func inc(x: Int) -> Int = x + 1

        @pure
        func isPositive(x: Int) -> Bool = x > 0

        @pure
        func fallbackTen() -> Int = 10

        @pure
        func halfIfEven(x: Int) -> Optional<Int> {
            if x - (x / 2) * 2 == 0 {
                return Some(x / 2)
            }
            return None
        }

        @pure
        func errLen(e: String) -> Int = std.string.length(e)

        @pure
        func okDouble(x: Int) -> Result<Int, String> = Ok(x * 2)

        @pure
        func recoverFromErr(e: String) -> Result<Int, Int> = Err(std.string.length(e))

        comptime {
            std.assert.staticAssert(1 + 1 == 2, "math sanity")
            assertEq(opt.unwrapOr(opt.map(Some(4), inc), 0), 5)
        }

        func main() {
            // Optional combinators
            let s: Optional<Int> := Some(4)
            let n: Optional<Int> := None
            assert(opt.isSome(s) && opt.isNone(n), "isSome/isNone")
            assertEq(opt.unwrapOr(n, 99), 99)
            assertEq(opt.unwrapOrElse(n, fallbackTen), 10)
            assertEq(opt.expect(s, "must exist"), 4)
            assert(opt.andThen(s, halfIfEven) == Some(2), "andThen")
            assert(opt.filter(Some(-3), isPositive) == None, "filter")
            assert(opt.orElse(n, Some(7)) == Some(7), "orElse")
            assert(opt.okOr(n, "missing") == Err("missing"), "okOr")

            // Result combinators
            let okV: Result<Int, String> := Ok(8)
            let errV: Result<Int, String> := Err("bad")
            assert(res.isOk(okV) && res.isErr(errV), "isOk/isErr")
            assertEq(res.unwrapOr(errV, 42), 42)
            assertEq(res.unwrapOrElse(errV, errLen), 3)
            assertEq(res.expect(okV, "must succeed"), 8)
            assert(res.map(okV, inc) == Ok(9), "map")
            assert(res.mapErr(errV, errLen) == Err(3), "mapErr")
            assert(res.andThen(okV, okDouble) == Ok(16), "andThen")
            assert(res.orElse(errV, recoverFromErr) == Err(3), "orElse")
            assert(res.ok(okV) == Some(8), "ok")
            assert(res.err(errV) == Some("bad"), "err")

            // Ordering & clamp
            match cmp.compare(3, 5) {
                Less => { println("less") }
                Equal => { println("eq") }
                Greater => { println("gt") }
            }
            assertEq(cmp.min(10, 4), 4)
            assertEq(cmp.max(10, 4), 10)
            assertEq(cmp.clamp(15, 0, 10), 10)
            assertEq(cmp.clamp(-5, 0, 10), 0)
            println("ok")
        }
        """
        try await runBothBackends(source, expectedOutput: "less\nok\n")

        // assertEq failure formats actual and expected
        await assertRuntimeTrapBothBackends(
            "func main() { assertEq(1, 2) }",
            containing: "expected 2, got 1"
        )
        // staticAssert failure triggers comptimeError
        await assertCompileError(
            "comptime { std.assert.staticAssert(false, \"boom static\") }\nfunc main() {}",
            containing: "boom static"
        )
    }

    // MARK: - 2. std.collections (Array, FixedArray, Map, Set, Deque, Algorithms)

    func testCollectionsDataStructuresAndAlgorithms() async throws {
        let source = """
        open std.collections

        object CollidingKey implements Hashable, Equatable {
            public let id: Int
            public func init(id: Int) { self.id := id }
            public func hash() -> UInt64 = UInt64(1)
            public operator ==(a: Self, b: Self) -> Bool = a.id == b.id
            public operator !=(a: Self, b: Self) -> Bool = a.id != b.id
        }

        func genericCount<C: IndexedCollection>(c: C) -> Int = c.count()

        @pure
        func isOdd(x: Int) -> Bool = x - (x / 2) * 2 != 0

        @pure
        func timesThree(x: Int) -> Int = x * 3

        @pure
        func sumAcc(acc: Int, x: Int) -> Int = acc + x

        @pure
        func descInt(a: Int, b: Int) -> Int = b - a

        func main() {
            // Extended Array methods
            var a := arrayWithCapacity<Int>(2)
            a.add(10)
            a.add(30)
            a.insert(1, 20)
            assert(a.first() == Some(10), "first")
            assert(a.last() == Some(30), "last")
            assert(a.tryGet(99) == None, "tryGet")
            a.swap(0, 2)
            assert(a == [30, 20, 10], "swap")
            a.reverse()
            assert(a == [10, 20, 30], "reverse")
            assert(a.slice(1, 3) == [20, 30], "slice")
            var b := a.clone()
            b.appendAll([40, 50])
            assert(b.pop() == Some(50), "pop")
            assertEq(b.count(), 4)

            // FixedArray extensions + IndexedCollection
            let fa := filledFixedArray<Int, 3>(7)
            assert(fa.first() == Some(7), "fa first")
            assert(fa.last() == Some(7), "fa last")
            assert(fa.tryGet(3) == None, "fa tryGet")
            assert(fa.toArray() == [7, 7, 7], "fa toArray")
            assertEq(genericCount(fa), 3)
            assertEq(genericCount(a), 3)

            // Map (linear probing, collisions, tombstones, rehash)
            var m := Map<String, Int>()
            assert(m.isEmpty(), "map starts empty")
            assert(m.set("k1", 100) == None, "map set new")
            assert(m.set("k1", 200) == Some(100), "map overwrite")
            assert(m.get("k1") == Some(200), "map get")
            assert(m.containsKey("k1"), "containsKey")
            assert(m.remove("k1") == Some(200), "map remove")
            assert(m.get("k1") == None, "map after remove")

            var cm := Map<CollidingKey, Int>()
            var idx := 0
            while idx < 24 {
                let prev := cm.set(CollidingKey(idx), idx * 10)
                assert(prev == None, "fresh colliding key")
                idx := idx + 1
            }
            assertEq(cm.count(), 24)
            assert(cm.get(CollidingKey(17)) == Some(170), "colliding get 17")
            assert(cm.remove(CollidingKey(5)) == Some(50), "colliding remove 5")
            assert(cm.get(CollidingKey(17)) == Some(170), "colliding get after tombstone")
            assertEq(cm.keys().count(), 23)
            assertEq(cm.values().count(), 23)
            assertEq(cm.entries().count(), 23)
            cm.clear()
            assert(cm.isEmpty(), "map cleared")

            // Set operations
            var s1 := Set<Int>()
            assert(s1.insert(1), "insert 1")
            assert(!s1.insert(1), "dup insert 1")
            assert(s1.insert(2), "insert 2")
            assert(s1.insert(3), "insert 3")
            var s2 := Set<Int>()
            assert(s2.insert(2), "s2 insert 2")
            assert(s2.insert(3), "s2 insert 3")
            assert(s2.insert(4), "s2 insert 4")
            assertEq(s1.unionWith(s2).count(), 4)
            assertEq(s1.intersectionWith(s2).count(), 2)
            assert(s1.differenceWith(s2).toArray() == [1], "differenceWith")
            assert(s1.intersectionWith(s2).isSubsetOf(s1), "subset")
            assert(s1.remove(2), "remove 2")
            assertEq(s1.count(), 2)

            // Deque (circular buffer + growth + IndexedCollection)
            var dq := Deque<Int>()
            dq.pushFront(2)
            dq.pushFront(1)
            dq.pushBack(3)
            dq.pushBack(4)
            dq.pushBack(5)
            dq.pushFront(0)
            assertEq(genericCount(dq), 6)
            assert(dq.peekFront() == Some(0), "peekFront")
            assert(dq.peekBack() == Some(5), "peekBack")
            assert(dq.popFront() == Some(0), "popFront")
            assert(dq.popBack() == Some(5), "popBack")
            assertEq(dq.get(0), 1)
            dq.clear()
            assert(dq.isEmpty(), "deque empty")

            // Algorithms
            let nums := range(1, 7)
            assert(contains(nums, 4), "contains 4")
            assert(indexOf(nums, 5) == Some(4), "indexOf")
            let odds := filter(nums, isOdd)
            assert(map(odds, timesThree) == [3, 9, 15], "map")
            assertEq(fold(odds, 0, sumAcc), 9)
            assert(any(nums, isOdd) && !all(nums, isOdd), "any/all")
            assert(find(nums, isOdd) == Some(1), "find")
            assertEq(countWhere(nums, isOdd), 3)
            let unsorted := [5, 1, 4, 2, 3]
            let sorted := sort(unsorted)
            assert(sorted == [1, 2, 3, 4, 5], "sort")
            assert(sortBy(unsorted, descInt) == [5, 4, 3, 2, 1], "sortBy")
            assert(binarySearch(sorted, 4) == Some(3), "binarySearch found")
            assert(binarySearch(sorted, 99) == None, "binarySearch missing")
            let zipped := zip([1, 2], ["a", "b", "c"])
            assertEq(zipped.count(), 2)
            println("collections ok")
        }
        """
        try await runBothBackends(source, expectedOutput: "collections ok\n")
    }

    // MARK: - 3. std.string, std.convert, std.math, std.path

    func testStringConvertMathAndPath() async throws {
        let source = """
        open std.string as str
        open std.convert as conv
        open std.math as math
        open std.path as path

        func main() {
            // Unicode scalar string operations
            let u := "  héllo🚀world  "
            let t := str.trim(u)
            assertEq(str.length(t), 11)
            assert(str.byteLength(t) > 11, "utf8 byte len > scalar len")
            assert(str.charAt(t, 5) == Some("🚀"), "charAt emoji")
            assert(str.charAt(t, 99) == None, "charAt oob")
            assert(str.slice(t, 1, 6) == Some("éllo🚀"), "slice")
            assert(str.indexOf(t, "🚀") == Some(5), "indexOf")
            assert(str.lastIndexOf("ababa", "ba") == Some(3), "lastIndexOf")
            assert(str.contains(t, "world"), "contains")
            assert(str.startsWith(t, "héllo"), "startsWith")
            assert(str.endsWith(t, "world"), "endsWith")
            assertEq(str.trimStart("  abc  "), "abc  ")
            assertEq(str.trimEnd("  abc  "), "  abc")
            assertEq(str.toLower("AbC"), "abc")
            assertEq(str.toUpper("aBc"), "ABC")
            assertEq(str.replace("foo-bar-foo", "foo", "baz"), "baz-bar-baz")
            assertEq(str.repeat("ab", 3), "ababab")
            assert(str.split("a,b,,c", ",") == ["a", "b", "", "c"], "split")
            assert(str.lines("one\\r\\ntwo\\nthree\\n") == ["one", "two", "three"], "lines")
            assert(str.chars("hi🚀") == ["h", "i", "🚀"], "chars")
            assertEq(str.join(["x", "y", "z"], ":"), "x:y:z")

            var sb := str.StringBuilder()
            sb.append("hello")
            sb.appendLine(" world")
            assertEq(sb.toString(), "hello world\\n")
            sb.clear()
            assert(sb.isEmpty(), "builder cleared")

            // Convert
            let minInt := -9223372036854775807 - 1
            assertEq(conv.intToString(minInt), "-9223372036854775808")
            assertEq(conv.uintToString(UInt64(18446744073709551615)), "18446744073709551615")
            assertEq(conv.boolToString(true), "true")
            assertEq(conv.toString(123), "123")
            assert(conv.parseInt(" -9223372036854775808 ") == Ok(minInt), "parseInt min")
            assert(conv.parseInt("9223372036854775808") == Err(conv.ParseError.Overflow("9223372036854775808")), "parseInt overflow")
            assert(conv.parseInt("12x") == Err(conv.ParseError.InvalidFormat("12x")), "parseInt invalid")
            assert(conv.parseInt("  ") == Err(conv.ParseError.EmptyInput), "parseInt empty")
            assert(conv.parseInt32("-2147483648") == Ok(Int32(-2147483648)), "parseInt32")
            assert(conv.parseUInt64("42") == Ok(UInt64(42)), "parseUInt64")
            assert(conv.parseBool("false") == Ok(false), "parseBool")
            match conv.parseFloat("3.5") {
                Ok(v) => { assert(v > 3.49 && v < 3.51, "parseFloat") }
                Err(_) => { panic("parseFloat failed") }
            }

            // Math
            assert(math.PI > 3.14 && math.TAU > 6.28 && math.E > 2.71, "constants")
            assertEq(math.abs(Int32(-42)), Int32(42))
            assertEq(math.sign(-99), -1)
            assertEq(math.sign(0), 0)
            assertEq(math.rem(17, 5), 2)
            assertEq(math.powInt(2, 10), 1024)
            assertEq(math.gcd(48, 18), 6)
            assertEq(math.lcm(12, 18), 36)
            assert(math.absFloat(math.sqrt(16.0) - 4.0) < 0.0001, "sqrt")
            assert(math.absFloat(math.cbrt(27.0) - 3.0) < 0.0001, "cbrt")
            assert(math.absFloat(math.hypot(3.0, 4.0) - 5.0) < 0.0001, "hypot")
            assert(math.isFinite(1.0) && !math.isNaN(1.0) && !math.isInfinite(1.0), "float predicates")

            // Path
            assert(path.isAbsolute("/a/b"), "abs")
            assert(!path.isAbsolute("a/b"), "rel")
            assertEq(path.join("/usr", "bin"), "/usr/bin")
            assertEq(path.dirname("/a/b/c.txt"), "/a/b")
            assertEq(path.basename("/a/b/c.txt"), "c.txt")
            assert(path.extension("/a/b/c.txt") == Some("txt"), "extension")
            assert(path.extension("/a/b/.gitignore") == None, "dotfile extension")
            assertEq(path.stem("/a/b/c.tar.gz"), "c.tar")
            assertEq(path.normalize("/a/b/../c/./d/"), "/a/c/d")
            assertEq(path.normalize("a/../../b"), "../b")
            println("str-conv-math-path ok")
        }
        """
        try await runBothBackends(source, expectedOutput: "str-conv-math-path ok\n")
    }

    // MARK: - 4. std.time & std.random

    func testTimeAndRandom() async throws {
        let source = """
        open std.time
        open std.random

        func main() {
            let d1 := durationFromMilliseconds(250)
            let d2 := durationFromSeconds(0.5)
            let sum := d1 + d2
            assertEq(sum.asMilliseconds(), Int64(750))
            assert(d2.compare(d1) > 0, "duration compare")

            let t0 := monotonicNow()
            sleep(durationFromMilliseconds(2))
            let t1 := monotonicNow()
            assert(t1.compare(t0) >= 0, "instant compare")
            assert(t1.elapsedSince(t0).asNanoseconds() >= Int64(0), "elapsed")
            assert(unixTimestampMs() > Int64(1000000000000), "unixTimestampMs")

            var r1 := Rng(UInt64(987654321))
            var r2 := Rng(UInt64(987654321))
            assertEq(r1.nextUInt64(), r2.nextUInt64())
            assertEq(r1.nextInt(-5, 5), r2.nextInt(-5, 5))
            let x := r1.nextInt(-5, 5)
            assert(x >= -5 && x <= 5, "range bounds")
            let f := r1.nextFloat()
            assert(f >= 0.0 && f < 1.0, "unit float bounds")
            let b1 := r1.nextBool()
            assert(b1 || !b1, "bool")

            // Effectful system random
            let s0 := seed()
            assert(s0 >= UInt64(0), "seed valid")
            let sr := nextInt(10, 20)
            assert(sr >= 10 && sr <= 20, "sys nextInt")
            let sf := nextFloat()
            assert(sf >= 0.0 && sf < 1.0, "sys nextFloat")
            let sb := nextBool()
            assert(sb || !sb, "sys bool")
            println("time-random ok")
        }
        """
        try await runBothBackends(source, expectedOutput: "time-random ok\n")
    }

    // MARK: - 5. std.io, std.env, std.fs

    func testStdIOAndEnvWithMockHost() async throws {
        let source = """
        open std.io
        open std.env

        func main() {
            write("prompt:")
            match readLine() {
                Some(line) => { writeLine("got=" ++ line) }
                None => { writeLine("eof") }
            }
            match readLine() {
                Some(line) => { writeLine("unexpected=" ++ line) }
                None => { writeLine("eof2") }
            }
            eprint("err1:")
            eprintln("err2")
            flush()

            let argv := args()
            assert(argv == ["--flag", "input.txt"], "args")
            match get("PATH") {
                Some(v) => { assert(!std.string.isEmpty(v), "PATH non-empty") }
                None => { panic("expected PATH env var") }
            }
            assert(get("LILA_DEFINITELY_MISSING_ENV_VAR_XYZ") == None, "missing env var")
            match currentDir() {
                Ok(dir) => { assert(!std.string.isEmpty(dir), "cwd non-empty") }
                Err(_) => { panic("currentDir failed") }
            }
        }
        """
        for backend in [LilaExecutionBackend.vm, LilaExecutionBackend.treeWalk] {
            let io = try await LilaInterpreter.runAndCaptureIO(
                source: source,
                stdinLines: ["alice"],
                programArgs: ["--flag", "input.txt"],
                backend: backend
            )
            XCTAssertEqual(io.stdout, "prompt:got=alice\neof2\n", "stdout mismatch on \(backend.rawValue)")
            XCTAssertEqual(io.stderr, "err1:err2\n", "stderr mismatch on \(backend.rawValue)")
        }
    }

    func testStdFsLifecycleAndErrors() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("LilaStdFsTest-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempDir) }

        let escapedRoot = tempDir.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        open std.fs
        open std.path as path

        func main() {
            let root := "\(escapedRoot)"
            let nested := path.join(root, "sub/dir")
            let filePath := path.join(nested, "data.txt")
            let missingPath := path.join(nested, "does_not_exist.txt")

            assert(!exists(root), "root does not exist initially")
            match createDir(nested) {
                Ok => {}
                Err(_) => { panic("createDir failed") }
            }
            assert(exists(nested) && isDir(nested) && !isFile(nested), "dir predicates")

            match writeText(filePath, "line1\\n") {
                Ok => {}
                Err(_) => { panic("writeText failed") }
            }
            assert(exists(filePath) && isFile(filePath) && !isDir(filePath), "file predicates")

            match appendText(filePath, "line2") {
                Ok => {}
                Err(_) => { panic("appendText failed") }
            }
            assert(readText(filePath) == Ok("line1\\nline2"), "readText")
            assert(listDir(nested) == Ok(["data.txt"]), "listDir")

            // Structured error mapping checks
            match readText(missingPath) {
                Err(NotFound(_)) => {}
                _ => { panic("expected NotFound") }
            }
            match readText(nested) {
                Err(IsDirectory(_)) => {}
                _ => { panic("expected IsDirectory") }
            }
            match listDir(filePath) {
                Err(NotDirectory(_)) => {}
                _ => { panic("expected NotDirectory") }
            }

            match removeFile(filePath) {
                Ok => {}
                Err(_) => { panic("removeFile failed") }
            }
            match removeDir(nested) {
                Ok => {}
                Err(_) => { panic("removeDir failed") }
            }
            assert(!exists(filePath) && !exists(nested), "removed cleanly")
            println("fs ok")
        }
        """
        for backend in [LilaExecutionBackend.vm, LilaExecutionBackend.treeWalk] {
            if fm.fileExists(atPath: tempDir.path) {
                try? fm.removeItem(at: tempDir)
            }
            let out = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: backend)
            XCTAssertEqual(out, "fs ok\n", "Backend \(backend.rawValue) mismatch")
        }
    }

    // MARK: - 6. Comptime Evaluation & Effect/Purity Enforcement

    func testComptimeStdlibAndEffectEnforcement() async throws {
        let comptimeProgram = """
        open std.string as str
        open std.convert as conv
        open std.math as math
        open std.collections
        open std.path as path
        open std.random { Rng }

        comptime func computeAllAtCompileTime() -> String {
            var m := Map<String, Int>()
            let mPrevA := m.set("a", 10)
            let mPrevB := m.set("b", 20)
            assert(mPrevA == None && mPrevB == None, "map init")
            var s := Set<Int>()
            assert(s.insert(5), "set insert")
            assert(!s.insert(5), "set dup")
            var dq := Deque<Int>()
            dq.pushBack(1)
            dq.pushFront(2)

            let sorted := sort([3, 1, 2])
            let p := path.normalize("/a/b/../c")
            var rng := Rng(UInt64(77))
            let r := rng.nextInt(1, 10)
            let sq := Int(math.sqrt(25.0))
            let sum := m.get("a")
            var sumVal := 0
            match sum {
                Some(v) => { sumVal := v }
                None => {}
            }
            let total := sumVal + s.count() + dq.count() + sorted.get(2) + sq
            let parsed := conv.parseInt("7")
            var pVal := 0
            match parsed {
                Ok(pv) => { pVal := pv }
                Err(_) => {}
            }
            assert(r >= 1 && r <= 10, "comptime rng")
            return str.toUpper(p) ++ ":" ++ conv.intToString(total + pVal)
        }

        let CT_SUMMARY := comptime computeAllAtCompileTime()

        func main() {
            println(CT_SUMMARY)
        }
        """
        try await runBothBackends(comptimeProgram, expectedOutput: "/A/C:28\n")

        // Effectful stdlib functions forbidden inside @pure
        await assertCompileError(
            "@pure func bad() { std.io.writeLine(\"hi\") }\nfunc main() {}"
        )
        await assertCompileError(
            "@pure func bad() -> Bool { return std.fs.exists(\"/tmp\") }\nfunc main() {}"
        )
        await assertCompileError(
            "@pure func bad() -> Array<String> { return std.env.args() }\nfunc main() {}"
        )
        await assertCompileError(
            "@pure func bad() -> Int64 { return std.time.unixTimestampMs() }\nfunc main() {}"
        )
        await assertCompileError(
            "@pure func bad() -> UInt64 { return std.random.seed() }\nfunc main() {}"
        )

        // Effectful stdlib functions forbidden in comptime
        await assertCompileError(
            "func main() { let x := comptime std.time.unixTimestampMs() }"
        )
        await assertCompileError(
            "func main() { let x := comptime std.fs.exists(\"/tmp\") }"
        )
    }
}
