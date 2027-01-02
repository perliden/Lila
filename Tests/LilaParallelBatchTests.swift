import XCTest
@testable import LilaCompiler

final class LilaParallelBatchTests: LilaTestCase {
    private let header = "open std.parallel.batch as batch\n"

    private func run(_ source: String, buildMode: LilaBuildMode = .debug) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source, buildMode: buildMode)
    }

    private func assertCompileError(
        _ source: String,
        matching check: (LilaCompileError) -> Bool,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            if !check(compileError) {
                XCTFail("Unexpected compile error: \(compileError)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    compileError.description.localizedCaseInsensitiveContains(substring),
                    "Expected error '\(compileError.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
            XCTAssertNotNil(compileError.span, "Expected diagnostic span, got \(compileError)", file: file, line: line)
        }
    }

    private func assertRuntimeTrap(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let runtimeError = error as? LilaRuntimeError,
                  case .trap(let msg) = runtimeError.kind else {
                XCTFail("Expected runtime trap, got \(error)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    msg.localizedCaseInsensitiveContains(substring),
                    "Expected trap message '\(msg)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertMatchesVMAndC(_ source: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let vm = try await LilaRunner.runAndCaptureIO(source: source)
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0, "C binary exited non-zero.\nstderr:\n\(c.stderr)\nstdout:\n\(c.stdout)", file: file, line: line)
        XCTAssertEqual(c.stdout, vm.stdout, "stdout mismatch between C backend and LilaVM", file: file, line: line)
        XCTAssertEqual(c.stderr, vm.stderr, "stderr mismatch between C backend and LilaVM", file: file, line: line)
    }

    private final class LockedText: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func append(_ s: String) { lock.lock(); value += s; lock.unlock() }
        func read() -> String { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func runCapturingStreamsAndError(_ source: String) async throws -> (stdout: String, stderr: String, error: Error?) {
        let out = LockedText()
        let err = LockedText()
        let host = LilaRuntimeHost(
            output: { out.append($0) },
            errorOutput: { err.append($0) },
            readLineHandler: { nil },
            flushHandler: {},
            programArgs: []
        )
        let runner = LilaRunner(runtimeHost: host)
        do {
            _ = try await runner.run(source: source)
            return (out.read(), err.read(), nil)
        } catch {
            return (out.read(), err.read(), error)
        }
    }

    private func dropCounts(from stderr: String, prefix: String = "drop:") -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for line in stderr.split(separator: "\n") {
            let s = String(line)
            if s.hasPrefix(prefix), let id = Int(s.dropFirst(prefix.count)) {
                counts[id, default: 0] += 1
            }
        }
        return counts
    }

    // MARK: - Core Pipelines, Stages & ChunkedArray

    func testCorePipelinesSourcesAndChunkedArrayVMAndCParity() async throws {
        let source = header + """
        @effects(Pure)
        fn add(a: Int, b: Int) -> Int = a + b

        @effects(Pure)
        fn stepMul(a: Int, b: Int) -> Int = a * 10 + b

        @effects(Pure)
        fn combineMul(a: Int, b: Int) -> Int = a * 100 + b

        @effects(Pure)
        fn evenTen(x: Int) -> Optional<Int> {
            if x mod 2 == 0 { return Some(x * 10) }
            return None
        }

        @effects(Pure)
        fn keepPositive(x: Int) -> Optional<Int> {
            if x > 0 { return Some(x) }
            return None
        }

        @effects(Pure)
        fn dupEach(x: Int) -> Array<Int> = [x, x + 100]

        @effects(Pure)
        fn onlyTwo(x: Int) -> Optional<Int> {
            if x == 2 { return Some(x) }
            return None
        }

        @effects(Pure)
        fn dbl(x: Int) -> Int = x * 2

        @effects(Pure)
        fn addView(x: view Int) -> Int = x * 2

        @effects(Pure)
        fn sumPositives(samples: Array<Int>, bias: Int) -> Int {
            return samples.asSlice()
                |> batch.fromSlice()
                |> batch.map(fn [bias] (x) = x + bias)
                |> batch.filterMap(keepPositive)
                |> batch.fold(initial: 0, step: add, combine: add, parts: 4)
        }

        @effects(Contained)
        object Box {
            isolated var v: Int := 0
            public fn init(v: Int) { self.v := v }
            @effects(Contained) public fn value() -> Int = self.v
            @effects(Contained) public mutating fn add(x: Int) { self.v := self.v + x }
        }

        @effects(Pure)
        fn toBox(x: Int) -> single mut ptr Box = Box(x)

        @effects(Contained)
        fn addBox(take a: single mut ptr Box, take b: single mut ptr Box) -> single mut ptr Box {
            a.add(b.value())
            return take a
        }

        fn main() {
            let nums: Array<Int> := [1, 2, 3, 4, 5]
            let samples: Array<Int> := [-2, 1, 2, -1, 3, 0]
            println(sumPositives(samples, 1))
            println(nums.asSlice() |> batch.fromSlice() |> batch.map(fn (x) = x * x) |> batch.collect())
            println(nums.asSlice() |> batch.fromSlice() |> batch.filterMap(evenTen) |> batch.collect())
            println(nums.asSlice() |> batch.fromSlice() |> batch.flatMap(dupEach) |> batch.collect())
            println(nums.asSlice() |> batch.fromSlice() |> batch.count())
            println(nums.asSlice() |> batch.fromSlice() |> batch.takeN(count: 3))
            println(nums.asSlice() |> batch.fromSlice() |> batch.takeN(count: 0))
            println(nums.asSlice() |> batch.fromSlice() |> batch.any(fn (x) = x > 4))
            println(nums.asSlice() |> batch.fromSlice() |> batch.any(fn (x) = x > 9))
            println(nums.asSlice() |> batch.fromSlice() |> batch.all(fn (x) = x > 0))
            println(nums.asSlice() |> batch.fromSlice() |> batch.all(fn (x) = x > 2))
            let empty: Array<Int> := []
            println(empty.asSlice() |> batch.fromSlice() |> batch.any(fn (x) = x > 0))
            println(empty.asSlice() |> batch.fromSlice() |> batch.all(fn (x) = x > 0))

            let only := nums.asSlice() |> batch.fromSlice(parts: 4) |> batch.filterMap(onlyTwo) |> batch.collectChunks()
            println(only.chunkCount())
            println(only.count())
            println(only.chunk(0))
            println(only.toArray())

            let chunks := nums.asSlice() |> batch.fromSlice(parts: 2) |> batch.collectChunks()
            println(chunks.chunkCount())
            println(chunks.chunk(0))
            println(chunks.chunk(1))
            println(chunks.isEmpty())
            println(chunks.toArray())

            var drain: Array<Int> := [10, 20, 30, 40]
            let drained := batch.fromDrain(mut drain) |> batch.map(fn (x) = x + 1) |> batch.collect()
            println(drained)
            println(drain.isEmpty())

            let plan := batch.fromSlice(nums.asSlice(), parts: 2)
            println(batch.collect(plan))
            println(batch.count(plan))

            println(batch.fromSliceMap(nums.asSlice(), dbl) |> batch.collect())
            println(batch.fromSliceMap(nums.asSlice(), addView) |> batch.collect())

            println(batch.fromSlice(nums.asSlice()) |> batch.fold(initial: 0, step: stepMul, combine: combineMul, parts: 2))
            println(batch.fromSlice(nums.asSlice()) |> batch.fold(initial: 999, step: stepMul, combine: combineMul, parts: 3))
            println(batch.fromSlice(empty.asSlice()) |> batch.fold(initial: 7, step: stepMul, combine: combineMul, parts: 4))
            println(batch.fromSlice(nums.asSlice()) |> batch.filterMap(fn (x) = keepPositive(x - 100)) |> batch.fold(initial: 8, step: stepMul, combine: combineMul, parts: 4))

            let initBox: single mut ptr Box := Box(100)
            let boxSum := nums.asSlice()
                |> batch.fromSlice()
                |> batch.map(toBox)
                |> batch.fold(initial: take initBox, step: addBox, combine: addBox, parts: 2)
            println(boxSum.value())
        }
        """
        let expected = """
        10
        [1, 4, 9, 16, 25]
        [20, 40]
        [1, 101, 2, 102, 3, 103, 4, 104, 5, 105]
        5
        [1, 2, 3]
        []
        true
        false
        true
        false
        false
        true
        1
        1
        [2]
        [2]
        2
        [1, 2, 3]
        [4, 5]
        false
        [1, 2, 3, 4, 5]
        [11, 21, 31, 41]
        true
        [1, 2, 3, 4, 5]
        5
        [2, 4, 6, 8, 10]
        [2, 4, 6, 8, 10]
        12345
        999123405
        7
        8
        115

        """
        let vm = try await run(source)
        XCTAssertEqual(vm, expected)
        try await assertMatchesVMAndC(source)
    }

    // MARK: - Pure Contexts, Comptime, Nesting & Synchronized Objects

    func testPureContextsComptimeNestingAndSynchronizedObject() async throws {
        let source = header + """
        @effects(Pure)
        fn pureSlice(nums: Array<Int>) -> Int {
            return nums.asSlice() |> batch.fromSlice() |> batch.map(fn (x) = x * 2) |> batch.count()
        }

        @effects(Pure)
        fn pureDrain() -> Array<Int> {
            var a: Array<Int> := [1, 2, 3, 4]
            return batch.fromDrain(mut a) |> batch.map(fn (x) = x * 2) |> batch.collect()
        }

        @effects(Pure)
        fn pureCondition(nums: Array<Int>) -> Bool {
            return nums.asSlice() |> batch.fromSlice() |> batch.any(fn (x) = x > 4)
        }

        @effects(Pure)
        fn pureComptime(nums: Array<Int>) -> Array<Int> {
            return nums.asSlice() |> batch.fromSlice() |> batch.map(fn (x) = x * 3) |> batch.collect()
        }

        @effects(Pure)
        fn innerMap(x: Int) -> Array<Int> {
            let vals: Array<Int> := [x, x + 10]
            return vals.asSlice() |> batch.fromSlice() |> batch.map(fn (v) = v * 2) |> batch.collect()
        }

        @effects(Contained)
        fn syncLocal() -> Int {
            let nums: Array<Int> := [1, 2, 3]
            return nums.asSlice() |> batch.fromSlice() |> batch.map(fn (x) = x * 2) |> batch.count()
        }

        synchronized object Counter {
            isolated var n: Int := 0
            @effects(Contained)
            public mutating fn add(x: Int) { self.n := self.n + x }
            @effects(Contained)
            public mutating fn batchCount(nums: Array<Int>) -> Int {
                let got := nums.asSlice() |> batch.fromSlice() |> batch.map(fn (x) = x * 2) |> batch.count()
                self.n := self.n + got
                return self.n
            }
        }

        fn main() {
            println(pureSlice([1, 2, 3, 4, 5]))
            println(pureDrain())
            println(pureCondition([1, 2, 5]))
            println(pureCondition([1, 2, 3]))
            println(comptime pureComptime([1, 2, 3]))
            let nums: Array<Int> := [1, 2, 3]
            println(nums.asSlice() |> batch.fromSlice() |> batch.flatMap(innerMap) |> batch.collect())
            println(syncLocal())
            let c := Counter()
            c.add(10)
            println(c.batchCount(nums))
        }
        """
        let expected = """
        5
        [2, 4, 6, 8]
        true
        false
        [3, 6, 9]
        [2, 22, 4, 24, 6, 26]
        3
        13

        """
        let vm = try await run(source)
        XCTAssertEqual(vm, expected)
        try await assertMatchesVMAndC(source)
    }

    // MARK: - Drain Cleanup, Laziness & Short-Circuiting

    func testDrainLazinessCleanupAndNoDoubleDrop() async throws {
        let source = header + """
        struct Drop {
            id: Int,
            deinit { Debug.println("drop:" ++ std.convert.toString(self.id)) }
        }

        @effects(Contained)
        fn readId(take d: Drop) -> Int = d.id

        fn main() {
            var a: Array<Drop> := [Drop(id: 0), Drop(id: 1), Drop(id: 2), Drop(id: 3)]
            let kept := batch.fromDrain(mut a, batchSize: 1) |> batch.takeN(count: 2)
            println(kept)
            println(a.isEmpty())

            var lazy: Array<Drop> := [Drop(id: 6), Drop(id: 7)]
            {
                let _plan := batch.fromDrain(mut lazy)
            }
            println(lazy.count())
            println(lazy.at(0).id)

            var gone: Array<Drop> := [Drop(id: 10), Drop(id: 11), Drop(id: 12)]
            let none := batch.fromDrain(mut gone) |> batch.takeN(count: 0)
            println(none)
            println(gone.isEmpty())
        }
        """
        let (stdout, stderr, err) = try await runCapturingStreamsAndError(source)
        XCTAssertNil(err)
        XCTAssertEqual(stdout, "[Drop(id: 0), Drop(id: 1)]\ntrue\n2\n6\n[]\ntrue\n")
        let counts = dropCounts(from: stderr)
        XCTAssertEqual(counts[0], 1)
        XCTAssertEqual(counts[1], 1)
        XCTAssertEqual(counts[2], 1)
        XCTAssertEqual(counts[3], 1)
        XCTAssertEqual(counts[6], 1)
        XCTAssertEqual(counts[7], 1)
        XCTAssertEqual(counts[10], 1)
        XCTAssertEqual(counts[11], 1)
        XCTAssertEqual(counts[12], 1)
    }

    func testTrapCleanupAndMinDecisiveTrapPriority() async throws {
        let dropSource = header + """
        struct Drop {
            id: Int,
            deinit { Debug.println("drop:" ++ std.convert.toString(self.id)) }
        }
        @effects(Contained)
        fn failAtTwo(take d: Drop) -> Int {
            if d.id == 2 { panic("two") }
            return d.id
        }
        fn main() {
            var ds: Array<Drop> := [Drop(id: 0), Drop(id: 1), Drop(id: 2), Drop(id: 3)]
            let _ := batch.fromDrain(mut ds, batchSize: 1) |> batch.map(failAtTwo) |> batch.collect()
        }
        """
        let (_, stderr, err) = try await runCapturingStreamsAndError(dropSource)
        XCTAssertNotNil(err)
        let counts = dropCounts(from: stderr)
        for id in 0...3 {
            XCTAssertEqual(counts[id], 1, "element \(id) should drop exactly once")
        }

        let trapFirst = header + """
        @effects(Pure)
        fn pred(x: Int) -> Bool {
            if x == 1 { panic("chunk1") }
            return x == 3
        }
        fn main() {
            let nums: Array<Int> := [0, 1, 2, 3]
            println(batch.fromSlice(nums.asSlice(), parts: 4) |> batch.any(pred))
        }
        """
        await assertRuntimeTrap(trapFirst, containing: "chunk1")

        let matchFirst = header + """
        @effects(Pure)
        fn pred(x: Int) -> Bool {
            if x == 3 { panic("chunk3") }
            return x == 1
        }
        fn main() {
            let nums: Array<Int> := [0, 1, 2, 3]
            println(batch.fromSlice(nums.asSlice(), parts: 4) |> batch.any(pred))
        }
        """
        let matchOut = try await run(matchFirst)
        XCTAssertEqual(matchOut, "true\n")

        let takeFirst = header + """
        @effects(Contained)
        fn mapKeepingUntilTwo(x: Int) -> Int {
            if x == 3 { panic("late-trap") }
            return x
        }
        fn main() {
            let nums: Array<Int> := [0, 1, 2, 3]
            println(batch.fromSlice(nums.asSlice(), parts: 2) |> batch.map(mapKeepingUntilTwo) |> batch.takeN(count: 2))
        }
        """
        let kept = try await run(takeFirst)
        XCTAssertEqual(kept, "[0, 1]\n")
    }

    // MARK: - Validation & Runtime Traps

    func testValidationRejectionsAndRuntimeTraps() async throws {
        await assertCompileError(header + """
        struct Raw {
            id: Int,
            deinit { Debug.println("raw") }
        }
        fn main() {
            let xs: Array<Raw> := [Raw(id: 1)]
            let _ := batch.fromSlice(xs.asSlice())
        }
        """, matching: { if case .constraintNotSatisfied = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; return false })

        await assertCompileError(header + """
        isolated object Graph {
            var n: Int := 0
            public fn init() {}
        }
        fn main() {
            var gs: Array<Graph> := [Graph(), Graph()]
            let _ := batch.fromDrain(mut gs)
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "isolated")

        await assertCompileError(header + """
        struct Noisy {
            deinit { println("ambient-drop") }
        }
        fn main() {
            var ds: Array<Noisy> := [Noisy()]
            let _ := batch.fromDrain(mut ds)
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; if case .sideEffectNotPermitted = $0.kind { return true }; return false }, containing: "ambient")

        await assertCompileError(header + """
        @effects(IO.Console)
        fn noisy(x: Int) -> Int { println("x"); return x }
        fn main() {
            let nums: Array<Int> := [1]
            let _ := batch.fromSlice(nums.asSlice()) |> batch.map(noisy) |> batch.collect()
        }
        """, matching: { if case .constraintNotSatisfied = $0.kind { return true }; if case .sideEffectNotPermitted = $0.kind { return true }; return false })

        await assertCompileError(header + """
        fn main() {
            let nums: Array<Int> := [1, 2]
            var c := 0
            let _ := batch.fromSlice(nums.asSlice()) |> batch.map(fn [mut c] (x) = x) |> batch.collect()
        }
        """, matching: { if case .typeMismatch = $0.kind { return true }; if case .constraintNotSatisfied = $0.kind { return true }; if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        fn escapePlan(nums: Array<Int>) -> batch.BatchPlan<local batch.SliceSource<Int>, Int, Int, batch.SliceIdentityStep<Int>> {
            return batch.fromSlice(nums.asSlice())
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @effects(Pure)
        fn bad(nums: Array<Int>) -> Array<Int> {
            return batch.fromDrain(mut nums) |> batch.collect()
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; if case .pureViolation = $0.kind { return true }; return false })

        do {
            _ = try await run(header + """
            fn main() {
                var a: Array<Int> := [1]
                let _ := mut a |> batch.fromDrain()
            }
            """)
            XCTFail("Expected mut on pipe LHS to be rejected")
        } catch is LilaParseError {
        } catch is LilaCompileError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        await assertRuntimeTrap(header + """
        fn main() {
            let a: Array<Int> := [1]
            let _ := batch.fromSlice(a.asSlice(), parts: -1)
        }
        """, containing: "parts must be >= 0")

        await assertRuntimeTrap(header + """
        fn main() {
            var a: Array<Int> := [1]
            let _ := batch.fromDrain(mut a, batchSize: -1)
        }
        """, containing: "batchSize must be >= 0")

        await assertRuntimeTrap(header + """
        @effects(Pure)
        fn plus(a: Int, b: Int) -> Int = a + b
        fn main() {
            var a: Array<Int> := [1]
            let _ := batch.fromDrain(mut a) |> batch.fold(initial: 0, step: plus, combine: plus, parts: 0)
        }
        """, containing: "parts must be >= 1")

        await assertRuntimeTrap(header + """
        fn main() {
            var a: Array<Int> := [1]
            let _ := batch.fromDrain(mut a) |> batch.takeN(count: -1)
        }
        """, containing: "takeN count must be >= 0")

        await assertRuntimeTrap(header + """
        fn main() {
            let a: Array<Int> := [1]
            let c := batch.fromSlice(a.asSlice()) |> batch.collectChunks()
            let _ := c.chunk(9)
        }
        """, containing: "ChunkedArray chunk index out of bounds")
    }

    // MARK: - Additional Source Maps, Borrow Locks, Noncopyable Cleanup

    func testExtraSourceMapsBorrowLocksAndNoncopyableChunkedArray() async throws {
        let source = header + """
        isolated object Graph {
            isolated var n: Int := 0
            public fn init(n: Int) { self.n := n }
            @effects(Pure)
            public fn read() -> Int = self.n
        }

        @effects(Pure)
        fn readGraph(g: view Graph) -> Int = g.read() + 1

        @effects(Pure)
        fn dbl(x: Int) -> Int = x * 2

        @effects(Pure)
        fn dblView(x: view Int) -> Int = x * 2

        fn main() {
            let nums: Array<Int> := [1, 2, 3, 4]
            println(batch.fromSliceMap(nums.asSlice(), dbl) |> batch.collect())
            println(batch.fromSliceMap(nums.asSlice(), dblView) |> batch.collect())

            let graphs: Array<Graph> := [Graph(1), Graph(2), Graph(3)]
            println(batch.fromSliceMap(graphs.asSlice(), readGraph) |> batch.collect())
            var drainGraphs: Array<Graph> := [Graph(4), Graph(5)]
            println(batch.fromDrainMap(mut drainGraphs, readGraph) |> batch.collect())
            println(drainGraphs.isEmpty())

            var temp: Array<Int> := [7, 8, 9]
            println(batch.fromDrain(mut temp) |> batch.collect())
            println(temp.count())
        }
        """
        let expected = """
        [2, 4, 6, 8]
        [2, 4, 6, 8]
        [2, 3, 4]
        [5, 6]
        true
        [7, 8, 9]
        0

        """
        let vm = try await run(source)
        XCTAssertEqual(vm, expected)
        try await assertMatchesVMAndC(source)

        await assertCompileError(header + """
        fn main() {
            var a: Array<Int> := [1, 2]
            let plan := batch.fromDrain(mut a)
            let _got := batch.collect(take plan)
            println(a.count())
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "while exclusive mutable borrow 'plan' is in scope")

        let cleanupSource = header + """
        struct Drop {
            id: Int,
            deinit { Debug.println("drop:" ++ std.convert.toString(self.id)) }
        }

        @effects(Pure)
        fn readDrop(d: view Drop) -> Int = d.id

        fn main() {
            var ds: Array<Drop> := [Drop(id: 0), Drop(id: 1)]
            println(batch.fromDrainMap(mut ds, readDrop) |> batch.collect())
            println(ds.isEmpty())

            var chunkedInput: Array<Drop> := [Drop(id: 10), Drop(id: 11), Drop(id: 12)]
            let chunks := batch.fromDrain(mut chunkedInput, batchSize: 2) |> batch.collectChunks()
            println(chunks.chunkCount())
            println(chunks.count())
            println(chunks.chunk(0).at(0).id)
            let flat := (take chunks).toArray()
            println(flat.count())
        }
        """
        let (vmOut, vmErr, vmError) = try await runCapturingStreamsAndError(cleanupSource)
        XCTAssertNil(vmError)
        XCTAssertEqual(vmOut, "[0, 1]\ntrue\n2\n3\n10\n3\n")
        let vmCounts = dropCounts(from: vmErr)
        for id in 0...1 {
            XCTAssertEqual(vmCounts[id], 1, "drop:\(id) should run exactly once")
        }
        for id in 10...12 {
            XCTAssertEqual(vmCounts[id], 1, "drop:\(id) should run exactly once")
        }
        let c = try LilaCBackend.compileAndRun(source: cleanupSource)
        XCTAssertEqual(c.exitCode, 0, c.stderr)
        XCTAssertEqual(c.stdout, vmOut)
        XCTAssertEqual(dropCounts(from: c.stderr), vmCounts)
    }

    // MARK: - Fold Trap Cleanup, C Trap Parity & Additional Validation

    func testFoldTrapCleanupAndAdditionalValidation() async throws {
        let foldTrap = header + """
        struct Drop {
            id: Int,
            deinit { Debug.println("drop:" ++ std.convert.toString(self.id)) }
        }

        @effects(Contained)
        fn step(take acc: Drop, take item: Drop) -> Drop {
            if item.id == 2 { panic("fold-trap") }
            return Drop(id: 200 + item.id)
        }

        fn main() {
            let initialDrop := Drop(id: 99)
            var ds: Array<Drop> := [Drop(id: 0), Drop(id: 1), Drop(id: 2), Drop(id: 3)]
            let _ := batch.fromDrain(mut ds) |> batch.fold(initial: take initialDrop, step: step, combine: step, parts: 1)
        }
        """
        let (_, vmErr, vmError) = try await runCapturingStreamsAndError(foldTrap)
        guard let runtimeError = vmError as? LilaRuntimeError,
              case .trap(let message) = runtimeError.kind else {
            XCTFail("Expected fold trap, got \(String(describing: vmError))")
            return
        }
        XCTAssertTrue(message.contains("fold-trap"))
        let vmCounts = dropCounts(from: vmErr)
        XCTAssertEqual(dropCounts(from: vmErr).values.reduce(0, +), 6)
        for id in [0, 1, 2, 3, 99, 201] {
            XCTAssertEqual(vmCounts[id], 1, "drop:\(id) should run exactly once")
        }
        let cFold = try LilaCBackend.compileAndRun(source: foldTrap)
        XCTAssertNotEqual(cFold.exitCode, 0)
        XCTAssertTrue(cFold.stderr.contains("fold-trap"))
        XCTAssertEqual(dropCounts(from: cFold.stderr), vmCounts)

        let cChunkTrap = try LilaCBackend.compileAndRun(source: header + """
        fn main() {
            let a: Array<Int> := [1]
            let chunks := batch.fromSlice(a.asSlice()) |> batch.collectChunks()
            let _ := chunks.chunk(9)
        }
        """)
        XCTAssertNotEqual(cChunkTrap.exitCode, 0)
        XCTAssertTrue(cChunkTrap.stderr.contains("ChunkedArray chunk index out of bounds"))

        await assertCompileError(header + """
        fn main() {
            let a: Array<Int> := [1, 2]
            let _ := batch.fromSlice(a.asSlice(), 2)
        }
        """, matching: { if case .defaultedParameterPassedPositionally = $0.kind { return true }; return false })

        await assertCompileError(header + """
        isolated object Graph {
            isolated var n: Int := 0
            @effects(Contained)
            public fn init(n: Int) { self.n := n }
            @effects(Pure)
            public fn read() -> Int = self.n
        }
        @effects(Contained)
        fn makeGraph(g: view Graph) -> Graph = Graph(g.read() + 1)
        fn main() {
            var gs: Array<Graph> := [Graph(1)]
            let _ := batch.fromDrainMap(mut gs, makeGraph)
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "isolated")

        await assertCompileError(header + """
        struct SyncHolder {
            p: sync const ptr Gate,
        }
        synchronized object Gate {
            isolated var n: Int := 0
            public fn init() {}
        }
        fn main() {
            var holders: Array<SyncHolder> := []
            let _ := batch.fromDrain(mut holders)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false })
    }

}
