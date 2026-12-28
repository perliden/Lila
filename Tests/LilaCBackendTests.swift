import XCTest
@testable import LilaCompiler

final class LilaCBackendTests: LilaTestCase {
    // MARK: - Differential Test Harness

    private func assertMatchesVM(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        programArgs: [String] = [],
        options: LilaCBuildOptions = LilaCBuildOptions(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmIO = try await LilaRunner.runAndCaptureIO(
            source: source,
            programArgs: programArgs,
            strictness: strictness,
            buildMode: buildMode
        )
        let cResult = try LilaCBackend.compileAndRun(
            source: source,
            strictness: strictness,
            buildMode: buildMode,
            programArgs: programArgs,
            options: options
        )
        XCTAssertEqual(cResult.exitCode, 0, "C binary exited non-zero.\nstderr:\n\(cResult.stderr)\nstdout:\n\(cResult.stdout)", file: file, line: line)
        XCTAssertEqual(cResult.stdout, vmIO.stdout, "stdout mismatch between C backend and LilaVM", file: file, line: line)
        XCTAssertEqual(cResult.stderr, vmIO.stderr, "stderr mismatch between C backend and LilaVM", file: file, line: line)
    }

    private func assertTrapsLikeVM(
        _ source: String,
        expectedStderrContains: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        var vmThrew = false
        do {
            _ = try await LilaRunner.runAndCaptureIO(source: source, strictness: strictness)
        } catch is LilaRuntimeError {
            vmThrew = true
        }
        XCTAssertTrue(vmThrew, "Expected LilaVM to throw LilaRuntimeError", file: file, line: line)

        let cResult = try LilaCBackend.compileAndRun(source: source, strictness: strictness)
        XCTAssertNotEqual(cResult.exitCode, 0, "Expected C binary to trap with non-zero exit code.\nstdout:\n\(cResult.stdout)", file: file, line: line)
        if let expectedStderrContains {
            XCTAssertTrue(
                cResult.stderr.localizedCaseInsensitiveContains(expectedStderrContains),
                "Expected C stderr '\(cResult.stderr)' to contain '\(expectedStderrContains)'",
                file: file,
                line: line
            )
        }
    }

    // MARK: - Stage 0b: Runtime Discovery, Determinism & CLI Smoke

    func testRuntimeDirectoryDiscoveryAndDeterministicEmit() throws {
        let runtimeDir = LilaCBackend.locateRuntimeDirectory()
        XCTAssertNotNil(runtimeDir, "Expected Runtime/C directory to be located")

        let source = """
        struct Point { x: Int, y: Int }
        @sideEffects(IO.Console)
        fn main() {
            let p := Point(x: 3, y: 4)
            println(p)
        }
        """
        let c1 = try LilaCBackend.emitC(source: source)
        let c2 = try LilaCBackend.emitC(source: source)
        XCTAssertEqual(c1, c2, "Emitted C output must be deterministic across invocations")
        XCTAssertTrue(c1.contains("#include \"lila_runtime.h\""))
        XCTAssertTrue(c1.contains("int main(int argc, char** argv)"))
    }

    func testMainExitCodes() async throws {
        let srcVoid = """
        @sideEffects(Pure)
        fn main() -> Void {}
        """
        let rVoid = try LilaCBackend.compileAndRun(source: srcVoid)
        XCTAssertEqual(rVoid.exitCode, 0)

        let srcI32 = """
        @sideEffects(Pure)
        fn main() -> Int32 {
            let code: Int32 := 42
            return code
        }
        """
        let rI32 = try LilaCBackend.compileAndRun(source: srcI32)
        XCTAssertEqual(rI32.exitCode, 42)

        let srcI64 = """
        @sideEffects(Pure)
        fn main() -> Int64 {
            return 7
        }
        """
        let rI64 = try LilaCBackend.compileAndRun(source: srcI64)
        XCTAssertEqual(rI64.exitCode, 7)

        let srcOverflowExit = """
        @sideEffects(Pure)
        fn main() -> Int64 {
            return 5000000000
        }
        """
        try await assertTrapsLikeVM(srcOverflowExit, expectedStderrContains: "overflow")
    }

    // MARK: - Stage 1: Arithmetic, Shifts, Conversions & Traps

    func testIntegerFloatStringArithmeticAndLogicalShifts() async throws {
        let source = """
        @sideEffects(IO.Console)
        fn main() {
            let a: Int8 := -1
            let s1: Int8 := 1
            println(a shr s1)
            let b: Int64 := -1
            println(b shr 1)
            let c: UInt16 := 0xF0F0
            let mask1: UInt16 := 0x0FF0
            let mask2: UInt16 := 0x000F
            let mask3: UInt16 := 0xFFFF
            println((c bitAnd mask1) bitOr mask2)
            println(c bitXor mask3)
            let z8: UInt8 := 0
            println(bitNot z8)
            println(17 div 5)
            println(17 mod 5)
            println(1.0)
            println(3.5 / 2.0)
            println("hello" ++ " " ++ "c")
            println("abc" == "abd")
            println("abc" == "abc")
            let f1: Float32 := 1.0
            let f2: Float32 := 2.5
            println(f1 + f2)
            println(true xor false)
            println(true xor true)
            let n: Int32 := -42
            let w: Int64 := Int64(n)
            println(w)
            let d: Float64 := 3.9
            println(Int64(d))
            println(Int64(-3.9))
            println(Float64(7))
        }
        """
        try await assertMatchesVM(source)
    }

    func testArithmeticAndConversionTrapsMatchVM() async throws {
        let traps: [(String, String)] = [
            // Signed add overflow
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x: Int64 := 9223372036854775807
                 let _ := x + 1
             }
             """, "overflow"),
            // Signed sub overflow
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x: Int64 := -9223372036854775807 - 1
                 let _ := x - 1
             }
             """, "overflow"),
            // Signed mul overflow
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x: Int64 := 9223372036854775807
                 let _ := x * 2
             }
             """, "overflow"),
            // Unary negate INT64_MIN
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x: Int64 := -9223372036854775807 - 1
                 let _ := -x
             }
             """, "overflow"),
            // INT64_MIN div -1
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x: Int64 := -9223372036854775807 - 1
                 let _ := x div -1
             }
             """, "overflow"),
            // INT64_MIN mod -1
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x: Int64 := -9223372036854775807 - 1
                 let _ := x mod -1
             }
             """, "overflow"),
            // Int division by zero
            ("""
             @sideEffects(Pure)
             fn main() {
                 let z := 0
                 let _ := 10 div z
             }
             """, "division by zero"),
            // Float division by zero
            ("""
             @sideEffects(Pure)
             fn main() {
                 let z := 0.0
                 let _ := 1.0 / z
             }
             """, "division by zero"),
            // Invalid shift amount
            ("""
             @sideEffects(Pure)
             fn main() {
                 let s := 64
                 let _ := 1 shl s
             }
             """, "shift"),
            // Negative shift amount
            ("""
             @sideEffects(Pure)
             fn main() {
                 let s := -1
                 let _ := 1 shr s
             }
             """, "shift"),
            // Narrowing conversion overflow
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x := 200
                 let _ := Int8(x)
             }
             """, "overflow"),
            // Float64 -> Float32 overflow
            ("""
             @sideEffects(Pure)
             fn main() {
                 let x := 1.0e300
                 let _ := Float32(x)
             }
             """, "overflow"),
            // Float -> Int NaN
            ("""
             @sideEffects(Pure)
             fn main() {
                 let z := 0.0
                 let x := 1.0e30
                 let _ := Int64(x)
                 let _ := z
             }
             """, "overflow"),
            // Explicit panic
            ("""
             @sideEffects(Pure)
             fn main() {
                 panic("boom!")
             }
             """, "boom!"),
        ]
        for (src, msg) in traps {
            try await assertTrapsLikeVM(src, expectedStderrContains: msg)
        }
    }

    // MARK: - Stage 1: Control Flow, Aggregates, Unions, Globals & Closures

    func testControlFlowRecursionAndGlobals() async throws {
        let source = """
        let gBase: Int := 10
        var gCounter: Int := gBase + 5
        let (gA, gB) := (100, 200)

        @sideEffects(Pure)
        fn fib(n: Int) -> Int {
            if n <= 1 { return n }
            return fib(n - 1) + fib(n - 2)
        }

        @sideEffects(IO.Console, Globals)
        fn main() {
            println(fib(10))
            println(gA + gB)
            println(gCounter)
            var sum := 0
            for i in 1..5 {
                if i == 3 { continue }
                sum := sum + i
            }
            println(sum)
            var k := 0
            while true {
                k := k + 1
                if k == 4 { break }
            }
            println(k)
        }
        """
        try await assertMatchesVM(source)
    }

    func testStructsTuplesObjectsUnionsAndFormatting() async throws {
        let source = """
        struct Empty {}
        struct Pair { z: Int, a: String }
        object Counter {
            var value: Int := 10
            @sideEffects(Pure)
            public fn init(start: Int) {
                self.value := start
            }
            @sideEffects(Contained)
            public mutating fn inc(by: Int) {
                self.value := self.value + by
            }
            @sideEffects(Pure)
            public fn get() -> Int {
                return self.value
            }
        }
        union Shape = Zero | Circle(radius: Int) | Square(side: Int)

        @sideEffects(Pure)
        fn area(s: Shape) -> Int {
            match s {
                Zero => { return 0 }
                Circle(r) => { return r * r * 3 }
                Square(side) => { return side * side }
            }
        }

        @sideEffects(Pure)
        fn divChecked(a: Int, b: Int) -> Result<Int, String> {
            if b == 0 { return Err("zero") }
            return Ok(a div b)
        }

        @sideEffects(Pure)
        fn compute(b: Int) -> Result<Int, String> {
            let v := try divChecked(20, b)
            return Ok(v + 1)
        }

        @sideEffects(IO.Console)
        fn main() {
            let e := Empty()
            println(e)
            let p := Pair(z: 9, a: "hi")
            println(p)
            println(p == Pair(z: 9, a: "hi"))
            println(p != Pair(z: 8, a: "hi"))
            let t := (1, "two", true)
            println(t)
            println(1..<5)
            println(1..5)
            var c := Counter(start: 3)
            c.inc(4)
            println(c.get())
            let s1 := Shape.Circle(radius: 2)
            let s2 := Shape.Square(side: 5)
            println(s1)
            println(area(s1))
            println(area(s2))
            println(s1 == Shape.Circle(radius: 2))
            println(s1 == s2)
            println(compute(4))
            println(compute(0))
        }
        """
        try await assertMatchesVM(source)
    }

    func testClosuresMutableCapturesAndHigherOrder() async throws {
        let source = """
        struct Box { n: Int }

        @sideEffects(Pure)
        fn makeAdder(base: Int) -> @sideEffects(Pure) (Int) -> Int {
            let add: @sideEffects(Pure) (Int) -> Int := @sideEffects(Pure) fn [base] (x: Int) -> Int = base + x
            return add
        }

        @sideEffects(Contained)
        fn makeCounter() -> single const ptr @sideEffects(Contained) () -> Int {
            var state: single mut ptr Box := Box(n: 0)
            let step: single const ptr @sideEffects(Contained) () -> Int := @sideEffects(Contained) fn [take state] () -> Int {
                state.n := state.n + 1
                return state.n
            }
            return take step
        }

        @sideEffects(Pure)
        fn applyTwice(f: view @sideEffects(Pure) (Int) -> Int, x: Int) -> Int {
            return f(f(x))
        }

        @sideEffects(Pure)
        fn doubleIt(x: Int) -> Int {
            return x * 2
        }

        @sideEffects(IO.Console)
        fn main() {
            let add10 := makeAdder(10)
            println(add10(5))
            let next := makeCounter()
            println(next())
            println(next())
            println(next())
            println(applyTwice(doubleIt, 3))
            println(applyTwice(@sideEffects(Pure) fn (v: Int) -> Int = v + 1, 10))
        }
        """
        try await assertMatchesVM(source)
    }

    // MARK: - Stage 2a: Ownership, Pointers, Borrows, Deinit & Multiple Const Ptr

    func testDeterministicDeinitOrderingAndOwnership() async throws {
        let source = """
        struct Res {
            id: Int
            deinit {
                println("deinit " ++ "r")
                println(self.id)
            }
        }
        struct Pair {
            first: Res
            second: Res
            deinit {
                println("pair")
            }
        }

        @sideEffects(IO.Console)
        fn consumePtr(take p: single const ptr Res) {
            let v: view Res := p
            println(v.id)
        }

        @sideEffects(IO.Console)
        fn main() {
            {
                let _ := Pair(first: Res(id: 1), second: Res(id: 2))
            }
            println("after pair")
            {
                var p: single mut ptr Res := Res(id: 10)
                let frozen: single const ptr Res := take p
                consumePtr(take frozen)
                println("after consume")
            }
            {
                var slot: Optional<single mut ptr Res> := Some(Res(id: 20))
                let extracted := take slot
                match extracted {
                    Some(p2) => {
                        println(p2.id)
                    }
                    None => {}
                }
                match slot {
                    Some(_) => { println("unexpected") }
                    None => { println("slot empty") }
                }
            }
            println("done")
        }
        """
        try await assertMatchesVM(source)
    }

    func testClosureOwnedCaptureDropsAtBlockExit() async throws {
        let source = """
        struct Data {
            id: Int
        }

        @sideEffects(IO.Console)
        fn main() {
            {
                var p: single const ptr Data := Data(id: 77)
                @sideEffects(Pure) fn readId [take p] () -> Int {
                    let v: view Data := p
                    return v.id
                }
                println(readId())
            }
            println("after block")
        }
        """
        try await assertMatchesVM(source)
    }

    func testBorrowsTwoLevelRebindAndMultipleConstPtr() async throws {
        let source = """
        struct Item {
            id: Int
            label: String
            deinit {
                println("drop item")
                println(self.id)
            }
        }

        @sideEffects(Contained)
        fn setTen(x: mut Int) {
            x := 10
        }

        @sideEffects(IO.Console)
        fn replacePtr(slot: mut (single const ptr Item)) {
            slot := Item(id: 2, label: "new")
        }

        @sideEffects(IO.Console)
        fn main() {
            var n := 5
            setTen(mut n)
            println(n)

            var slot: single const ptr Item := Item(id: 1, label: "old")
            replacePtr(mut slot)
            let v: view Item := slot
            println(v.label)

            var s: single mut ptr String := "shared"
            let m1: multiple const ptr String := take s
            let m2: multiple const ptr String := m1
            println(m1 == m2)
            println(m2)

            var acc := "a"
            for i in 0..<20 {
                acc := acc ++ "b"
            }
            println(acc)
        }
        """
        try await assertMatchesVM(source)
    }

    func testDebugPrintlnMatchesVMInDebugAndReleaseModes() async throws {
        let source = """
        @sideEffects(IO.Console)
        fn main() {
            Debug.println("trace")
            println("ok")
        }
        """
        try await assertMatchesVM(source, buildMode: .debug)
        try await assertMatchesVM(source, buildMode: .release)
    }

    // MARK: - Stages 2a & 2b: Isolated Objects, `link T`, Arena & Mark-and-Sweep GC

    func testIsolatedObjectCyclicGraphAndTeardown() async throws {
        let source = """
        struct Owned {
            id: Int
            deinit {
                println("owned drop")
                println(self.id)
            }
        }

        isolated object Graph {
            isolated var head: Optional<link Node> := None
            isolated var marker: Owned := Owned(id: 99)

            @sideEffects(Pure)
            public fn init() {}

            @sideEffects(Contained)
            public mutating fn buildCycle() {
                var a: link Node := Node(value: 1, next: None)
                var b: single mut ptr Node := Node(value: 2, next: Some(a))
                var bl: link Node := take b
                a.next := Some(bl)
                self.head := Some(a)
            }

            @sideEffects(Contained)
            public mutating fn sumCycle() -> Int {
                match self.head {
                    None => { return 0 }
                    Some(a) => {
                        match a.next {
                            None => { return a.value }
                            Some(b) => {
                                match b.next {
                                    None => { return a.value + b.value }
                                    Some(back) => {
                                        if back == a {
                                            return a.value + b.value
                                        }
                                        return -1
                                    }
                                }
                            }
                        }
                    }
                }
            }

            @sideEffects(IO.Console)
            deinit {
                println("graph deinit")
            }
        } where {
            struct Node {
                value: Int
                next: Optional<link Node>
            }
        }

        @sideEffects(IO.Console)
        fn main() {
            {
                var g := Graph()
                g.buildCycle()
                println(g.sumCycle())
            }
            println("after graph")
        }
        """
        try await assertMatchesVM(source)
    }

    func testRegionGCMarkSweepAcrossThresholdAndReclaimsGarbage() async throws {
        let source = """
        isolated object Churn {
            isolated var anchor: Optional<link Node> := None

            @sideEffects(Pure)
            public fn init() {}

            @sideEffects(Contained)
            public mutating fn runChurn() -> Int {
                var kept: link Node := Node(value: 42, next: None)
                kept.next := Some(kept)
                self.anchor := Some(kept)

                var stackRoot: link Node := Node(value: 7, next: None)
                var i := 0
                while i < 700 {
                    var garbageA: link Node := Node(value: i, next: None)
                    var garbageB: link Node := Node(value: i + 1, next: Some(garbageA))
                    garbageA.next := Some(garbageB)
                    i := i + 1
                }
                return stackRoot.value
            }

            @sideEffects(Contained)
            public mutating fn checkAnchor() -> Int {
                match self.anchor {
                    None => { return -1 }
                    Some(n) => {
                        match n.next {
                            None => { return -2 }
                            Some(selfRef) => {
                                if selfRef == n { return n.value }
                                return -3
                            }
                        }
                    }
                }
            }
        } where {
            struct Node {
                value: Int
                next: Optional<link Node>
            }
        }

        @sideEffects(IO.Console)
        fn main() {
            var c := Churn()
            println(c.runChurn())
            println(c.checkAnchor())
        }
        """
        try await assertMatchesVM(source)

        // Verify emitted C wires shadow-root frame push and region GC triggers.
        let cSource = try LilaCBackend.emitC(source: source)
        XCTAssertTrue(cSource.contains("lila_region_maybe_gc"))
        XCTAssertTrue(cSource.contains("lila_gc_push_frame"))
    }

    func testRegionGCReclaimsUnreachableCyclicSlotsAndRunsDropFn() throws {
        let probeC = """
        #include "lila_runtime.h"
        #include <stdio.h>

        static int g_drops = 0;

        typedef struct Node {
            struct NodeSlot* next;
            int value;
        } Node;

        typedef struct NodeSlot {
            LilaRegionSlotHeader header;
            Node value;
        } NodeSlot;

        static void trace_node(void* payload, LilaRegion* target, uint64_t epoch) {
            Node* n = (Node*)payload;
            if (n->next) {
                lila_region_mark_slot(&n->next->header, target, epoch);
            }
        }

        static void drop_node(void* payload) {
            (void)payload;
            g_drops += 1;
        }

        static void trace_node_ptr(void* addr, LilaRegion* target, uint64_t epoch) {
            NodeSlot** p = (NodeSlot**)addr;
            if (*p) {
                lila_region_mark_slot(&(*p)->header, target, epoch);
            }
        }

        int main(void) {
            LilaRegion* r = lila_region_create();
            NodeSlot* root = (NodeSlot*)lila_region_alloc_slot(
                r, sizeof(NodeSlot), (uint32_t)offsetof(NodeSlot, value), trace_node, drop_node
            );
            root->value.value = 99;
            root->value.next = root;

            LilaGcRootEntry entries[1] = { { &root, trace_node_ptr } };
            LilaGcRootFrame frame = { NULL, 1, entries };
            lila_gc_push_frame(&frame);

            for (int i = 0; i < 300; i++) {
                NodeSlot* a = (NodeSlot*)lila_region_alloc_slot(
                    r, sizeof(NodeSlot), (uint32_t)offsetof(NodeSlot, value), trace_node, drop_node
                );
                NodeSlot* b = (NodeSlot*)lila_region_alloc_slot(
                    r, sizeof(NodeSlot), (uint32_t)offsetof(NodeSlot, value), trace_node, drop_node
                );
                a->value.next = b;
                b->value.next = a;
                lila_region_maybe_gc(r);
            }

            lila_region_collect(r);
            size_t after_collect = r->live_count;
            int drops_after_collect = g_drops;
            int root_alive = root->header.alive;
            int root_val = root->value.value;

            lila_gc_pop_frame();
            lila_region_dispose(r);

            printf("%zu %d %d %d %d\\n", after_collect, drops_after_collect, root_alive, root_val, g_drops);
            return 0;
        }
        """
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lila-gcprobe-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { do { try fm.removeItem(at: tempDir) } catch { _ = error } }
        let binURL = tempDir.appendingPathComponent("probe")
        try LilaCBackend.compileToBinary(cSource: probeC, outputURL: binURL)

        let proc = Process()
        proc.executableURL = binURL
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        // 1 live root slot, 600 unreachable cyclic slots dropped during collect, root stayed alive (99), 601 total drops after dispose
        XCTAssertEqual(out, "1 600 1 99 601")
    }

    func testCLIEmitCAndBuildSmoke() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lila-clismoke-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { do { try fm.removeItem(at: tempDir) } catch { _ = error } }

        let srcURL = tempDir.appendingPathComponent("hello.lila")
        let cURL = tempDir.appendingPathComponent("hello.c")
        let binURL = tempDir.appendingPathComponent("hello")
        let source = """
        @sideEffects(IO.Console)
        fn main() {
            println("hello from lila build")
        }
        """
        try source.write(to: srcURL, atomically: true, encoding: .utf8)

        let lilaBin = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/lila")
        XCTAssertTrue(fm.fileExists(atPath: lilaBin.path), "Expected built lila CLI at \(lilaBin.path)")

        func run(_ exe: URL, _ args: [String]) throws -> (Int32, String, String) {
            let p = Process()
            p.executableURL = exe
            p.arguments = args
            let outP = Pipe()
            let errP = Pipe()
            p.standardOutput = outP
            p.standardError = errP
            try p.run()
            let o = String(decoding: outP.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let e = String(decoding: errP.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, o, e)
        }

        let emitRes = try run(lilaBin, ["emit-c", "-o", cURL.path, srcURL.path])
        XCTAssertEqual(emitRes.0, 0, "emit-c failed: \(emitRes.2)")
        XCTAssertTrue(fm.fileExists(atPath: cURL.path))

        let buildRes = try run(lilaBin, ["build", "-o", binURL.path, srcURL.path])
        XCTAssertEqual(buildRes.0, 0, "build failed: \(buildRes.2)")
        XCTAssertTrue(fm.fileExists(atPath: binURL.path))

        let execRes = try run(binURL, [])
        XCTAssertEqual(execRes.0, 0, "built binary failed: \(execRes.2)")
        XCTAssertEqual(execRes.1, "hello from lila build\n")
    }

    // MARK: - Stage 3a: Buffers, Collections, COW, Reverse Drop, Strings, Math, PRNG, readLine

    func testStage3aCollectionsCOWAndReverseDrop() async throws {
        let source = """
        open std.collections { Array, FixedArray, Deque, Map, Set, Slice, MutSlice, sort }
        open std.convert { toString }
        open std.string { StringBuilder, sliceBytes }

        object Res {
            let id: Int

            @sideEffects(Pure)
            public fn init(id: Int) {
                self.id := id
            }

            @sideEffects(IO.Console)
            deinit {
                println("drop:" ++ toString(self.id))
            }
        }

        @sideEffects(IO.Console)
        fn testArrayReverseDrop() {
            var arr := Array<Res>()
            arr.add(Res(id: 1))
            arr.add(Res(id: 2))
            arr.add(Res(id: 3))
            println("len=" ++ toString(arr.count()))
        }

        @sideEffects(IO.Console)
        fn testContainersAndSlices() {
            var nums := Array<Int>()
            nums.add(30)
            nums.add(10)
            nums.add(20)
            var copy := nums.clone()
            copy.set(0, 99)
            println(nums)
            println(copy)

            var fa := FixedArray<Int, 3>()
            fa.set(0, 5)
            fa.set(1, 8)
            fa.set(2, 5)
            println(fa)

            let sl: Slice<Int> := nums.asSlice()
            println(sl)
            {
                var ms: MutSlice<Int> := copy.asMutSlice()
                ms.set(1, 42)
            }
            println(copy)

            var dq := Deque<Int>()
            dq.pushBack(2)
            dq.pushFront(1)
            dq.pushBack(3)
            println(dq.popFront())
            println(dq.popBack())
            println(dq.count())

            var m := Map<String, Int>()
            let _ := m.set("a", 10)
            let _ := m.set("b", 20)
            let _ := m.set("a", 15)
            println(m.get("a"))
            println(m.containsKey("b"))
            println(m.remove("b"))
            println(m.count())

            var s := Set<String>()
            println(s.insert("x"))
            println(s.insert("x"))
            println(s.contains("x"))
            println(s.remove("x"))
            println(s.count())

            var sb := StringBuilder()
            sb.append("hi ")
            sb.append("lila")
            let built := sb.toString()
            let ss := sliceBytes(built, 3, 7)
            println(ss)
            let s1 := "hi lila"
            let ss2 := sliceBytes(s1, 3, 7)
            println(ss == ss2)
        }

        @sideEffects(IO.Console)
        fn main() {
            testArrayReverseDrop()
            testContainersAndSlices()
        }
        """
        try await assertMatchesVM(source)

        // UTF-8 boundary trap parity for StringSlice.
        let badSlice = """
        open std.string { sliceBytes }

        @sideEffects(IO.Console)
        fn main() {
            let s := "héllo"
            let bad := sliceBytes(s, 2, 3)
            println(bad)
        }
        """
        try await assertTrapsLikeVM(badSlice, expectedStderrContains: "boundary")
    }

    func testStage3aStringsMathConvertRngAndReadLine() async throws {
        let source = """
        open std.string { length, byteLength, charAt, slice, indexOf, lastIndexOf, toLower, toUpper, trim, trimStart, trimEnd, replace, split, join }
        open std.math { sqrt, cbrt, pow, floor, ceil, round, trunc, hypot, isNaN, isInfinite, isFinite }
        open std.convert { parseInt, parseFloat, floatToString }
        open std.random { Rng }
        open std.io { readLine }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let uni := "héllo 🌍"
            println(length(uni))
            println(byteLength(uni))
            println(charAt(uni, 1))
            println(charAt(uni, 6))
            println(slice(uni, 1, 5))
            println(indexOf(uni, "llo"))
            println(lastIndexOf("ababa", "ba"))
            println(toLower("HéLLO"))
            println(toUpper("héllo"))
            println("[" ++ trim("  hi  ") ++ "]")
            println("[" ++ trimStart("  hi  ") ++ "]")
            println("[" ++ trimEnd("  hi  ") ++ "]")
            println(replace("foo-bar-foo", "foo", "baz"))
            let parts := split("a,b,c", ",")
            println(join(parts, "|"))

            println(sqrt(9.0))
            println(cbrt(27.0))
            println(pow(2.0, 5.0))
            println(floor(2.9))
            println(ceil(2.1))
            println(round(2.5))
            println(trunc(-2.9))
            println(hypot(3.0, 4.0))
            println(isFinite(1.5))
            println(isNaN(0.0))
            println(isInfinite(0.0))

            println(parseInt("42"))
            println(parseFloat("3.25"))
            println(parseFloat("0x10"))
            println(parseFloat("1_000.5"))
            println(floatToString(1.5))

            var rng := Rng(seed: 12345)
            println(rng.nextUInt64())
            println(rng.nextUInt64())
            println(rng.nextFloat() >= 0.0)

            println(readLine())
            println(readLine())
            println(readLine())
        }
        """
        let input = "first line\r\nsecond line\n"
        let vmIO = try await LilaRunner.runAndCaptureIO(
            source: source,
            stdinLines: ["first line", "second line"]
        )
        let cResult = try LilaCBackend.compileAndRun(
            source: source,
            stdinData: Data(input.utf8)
        )
        XCTAssertEqual(cResult.exitCode, 0, "C stderr:\n\(cResult.stderr)")
        XCTAssertEqual(cResult.stdout, vmIO.stdout)
        XCTAssertEqual(cResult.stderr, vmIO.stderr)
    }

    // MARK: - Stage 3b: POSIX fs, env, time, random

    func testStage3bFsEnvTimeAndRandom() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lila-c3b-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { do { try fm.removeItem(at: tempDir) } catch { _ = error } }

        let base = tempDir.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        open std.fs { createDir, writeText, appendText, readText, listDir, exists, isFile, isDir, removeFile, removeDir, FsError }
        open std.env { args, get, currentDir }
        open std.time { monotonicNow, unixTimestampMs, sleep, durationFromMilliseconds }
        open std.random { seed }

        @sideEffects(IO.Console, IO.FileSystem, Environment, Time, Random, Blocking)
        fn main() {
            let root := "\(base)/sub"
            let f1 := root ++ "/a.txt"
            let f2 := root ++ "/b.txt"

            match createDir(root) {
                Ok(_) => { println("mkdir ok") }
                Err(e) => { println(e) }
            }
            let _ := writeText(f1, "hello")
            let _ := appendText(f1, " world")
            let _ := writeText(f2, "second")

            println(exists(f1))
            println(isFile(f1))
            println(isDir(root))
            match readText(f1) {
                Ok(text) => { println(text) }
                Err(e) => { println(e) }
            }
            match listDir(root) {
                Ok(entries) => { println(entries) }
                Err(e) => { println(e) }
            }
            match readText(root ++ "/missing.txt") {
                Ok(_) => { println("unexpected ok") }
                Err(FsError.NotFound(_)) => { println("not found ok") }
                Err(_) => { println("other err") }
            }
            let _ := removeFile(f1)
            let _ := removeDir(root)
            println(exists(root))

            let a := args()
            println(a)
            println(get("LILA_MISSING_ENV_KEY_XYZ"))
            match currentDir() {
                Ok(cwd) => { println(cwd != "") }
                Err(_) => { println(false) }
            }

            let t0 := monotonicNow()
            sleep(durationFromMilliseconds(5))
            let t1 := monotonicNow()
            println(t1.elapsedSince(t0).asNanoseconds() >= 0)
            println(unixTimestampMs() > 0)
            let r1 := seed()
            let r2 := seed()
            println(r1 != r2)
        }
        """
        let progArgs = ["alpha", "beta"]
        let vmIO = try await LilaRunner.runAndCaptureIO(source: source, programArgs: progArgs)
        let cResult = try LilaCBackend.compileAndRun(source: source, programArgs: progArgs)
        XCTAssertEqual(cResult.exitCode, 0, "C stderr:\n\(cResult.stderr)")
        XCTAssertEqual(cResult.stdout, vmIO.stdout)
        XCTAssertEqual(cResult.stderr, vmIO.stderr)
    }

    // MARK: - Stage 4: Synchronized Objects, Threads, Invocations & Channels

    func testStage4SynchronizedObjectReentrantAndMultiThread() async throws {
        let source = """
        open std.threads { launch, join }

        synchronized object Counter {
            isolated var value: Int := 0

            @sideEffects(Contained)
            public fn init() {}

            @sideEffects(Contained)
            public mutating fn addOne() {
                self.value := self.value + 1
            }

            @sideEffects(Contained)
            public mutating fn addViaReentrant(n: Int) {
                var i := 0
                while i < n {
                    self.addOne()
                    i := i + 1
                }
            }

            @sideEffects(Contained)
            public fn get() -> Int {
                return self.value
            }
        }

        @sideEffects(Sync.Write)
        fn worker(c: sync mut ptr Counter, count: Int) -> Int {
            c.addViaReentrant(count)
            return count
        }

        @sideEffects(IO.Console, Sync, Threads, Blocking)
        fn main() {
            let c := Counter()
            let t1 := launch(invocation worker(c, 500))
            let t2 := launch(invocation worker(c, 500))
            let t3 := launch(invocation worker(c, 500))
            let t4 := launch(invocation worker(c, 500))
            let sum := join(take t1) + join(take t2) + join(take t3) + join(take t4)
            println(sum)
            println(c.get())
        }
        """
        try await assertMatchesVM(source)
    }

    func testStage4ThreadsInvocationsAndOrphanCleanup() async throws {
        let source = """
        open std.threads { launch, join }
        open std.convert { toString }
        open std.time { sleep, durationFromMilliseconds }

        struct Box { v: Int }

        object Item {
            public let id: Int

            @sideEffects(Pure)
            public fn init(id: Int) {
                self.id := id
            }

            @sideEffects(IO.Console)
            deinit {
                println("item-drop:" ++ toString(self.id))
            }
        }

        @sideEffects(IO.Console)
        fn makeItem(id: Int) -> Item {
            return Item(id: id)
        }

        @sideEffects(IO.Console)
        fn consumeItem(item: Item) -> Int {
            return item.id
        }

        @sideEffects(Contained)
        fn readBox(take p: single const ptr Box) -> Int {
            return p.v + 1
        }

        @sideEffects(IO.Console, Threads, Time, Blocking)
        fn main() {
            let p: single const ptr Box := Box(v: 41)
            let h := launch(invocation readBox(take p))
            println(join(take h))

            {
                let unconsumed := invocation consumeItem(Item(id: 7))
                println("before-drop-inv")
            }
            println("after-drop-inv")

            {
                let detached := launch(invocation makeItem(9))
                println("detached")
            }
            sleep(durationFromMilliseconds(50))
            println("after-detach")
        }
        """
        let cResult = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(cResult.exitCode, 0, "C stderr:\n\(cResult.stderr)")
        XCTAssertTrue(cResult.stdout.contains("42\n"), "stdout:\n\(cResult.stdout)")
        XCTAssertTrue(cResult.stdout.contains("item-drop:7\n"), "Unconsumed invocation payload was not dropped!\nstdout:\n\(cResult.stdout)")
        XCTAssertTrue(cResult.stdout.contains("item-drop:9\n"), "Orphaned detached thread result was not dropped!\nstdout:\n\(cResult.stdout)")
    }

    func testStage4ChannelsOneShotSpscAndMpsc() async throws {
        let source = """
        open std.threads { launch, join }
        open std.convert { toString }
        open std.channels { SendResult, TrySendResult, RecvResult, TryRecvResult }
        open std.channels.oneshot as oneshot
        open std.channels.channel as chan
        open std.channels.mpsc as mpsc

        object Msg {
            public let id: Int

            @sideEffects(Pure)
            public fn init(id: Int) {
                self.id := id
            }

            @sideEffects(IO.Console)
            deinit {
                println("msg-drop:" ++ toString(self.id))
            }
        }

        @sideEffects(Channels.Send, Blocking)
        fn spscProducer(take tx: single mut ptr chan.Sender<Int>, n: Int) -> Int {
            var i := 1
            while i <= n {
                match tx.send(i) {
                    SendResult.Sent => {}
                    SendResult.Disconnected(_) => { return -1 }
                }
                i := i + 1
            }
            return n
        }

        @sideEffects(Channels.Send, Blocking)
        fn mpscProducer(take tx: single mut ptr mpsc.MpscSender<Int>, base: Int, count: Int) -> Int {
            var i := 0
            while i < count {
                match tx.send(base + i) {
                    SendResult.Sent => {}
                    SendResult.Disconnected(_) => { return -1 }
                }
                i := i + 1
            }
            return count
        }

        @sideEffects(IO.Console, Channels, Threads, Blocking)
        fn main() {
            // 1. OneShot
            let (otx, orx) := oneshot.create<String>()
            let _ := oneshot.send(take otx, "ping")
            match oneshot.recv(take orx) {
                RecvResult.Value(s) => { println("oneshot:" ++ s) }
                RecvResult.Closed => { println("oneshot:closed") }
            }

            // 2. SPSC bounded + trySend/tryRecv
            let (tx, rx) := chan.bounded<Int>(2)
            match rx.tryRecv() {
                TryRecvResult.Empty => { println("tryRecv:empty") }
                _ => { println("tryRecv:bad") }
            }
            let _ := tx.trySend(10)
            let _ := tx.trySend(20)
            match tx.trySend(30) {
                TrySendResult.Full(v) => { println("trySend:full:" ++ toString(v)) }
                _ => { println("trySend:bad") }
            }
            match rx.tryRecv() {
                TryRecvResult.Value(v) => { println("got:" ++ toString(v)) }
                _ => { println("bad") }
            }
            match rx.tryRecv() {
                TryRecvResult.Value(v) => { println("got:" ++ toString(v)) }
                _ => { println("bad") }
            }
            chan.closeSender(take tx)
            chan.closeReceiver(take rx)

            // 3. SPSC FIFO unread drop on receiver close
            {
                let (mtx, mrx) := chan.bounded<Msg>(4)
                let _ := mtx.trySend(Msg(id: 1))
                let _ := mtx.trySend(Msg(id: 2))
                let _ := mtx.trySend(Msg(id: 3))
                chan.closeReceiver(take mrx)
                chan.closeSender(take mtx)
            }

            // 4. SPSC rendezvous across threads
            let (rtx, rrx) := chan.rendezvous<Int>()
            let pt := launch(invocation spscProducer(take rtx, 5))
            var rsum := 0
            var done := false
            while not done {
                match rrx.recv() {
                    RecvResult.Value(v) => { rsum := rsum + v }
                    RecvResult.Closed => { done := true }
                }
            }
            let _ := join(take pt)
            println("rendezvous:" ++ toString(rsum))

            // 5. MPSC bounded with cloned senders
            let (mtx2, mrx2) := mpsc.bounded<Int>(2)
            let mtx3 := mtx2.clone()
            let mp1 := launch(invocation mpscProducer(take mtx2, 1, 5))
            let mp2 := launch(invocation mpscProducer(take mtx3, 101, 5))
            var msum := 0
            var mdone := false
            while not mdone {
                match mrx2.recv() {
                    RecvResult.Value(v) => { msum := msum + v }
                    RecvResult.Closed => { mdone := true }
                }
            }
            let _ := join(take mp1)
            let _ := join(take mp2)
            println("mpsc:" ++ toString(msum))
        }
        """
        try await assertMatchesVM(source)
    }

    func testMpmcChannelsBoundedRendezvousDrainAndReentrancy() async throws {
        let source = """
        open std.threads { launch, join }
        open std.convert { toString }
        open std.channels { SendResult, TrySendResult, RecvResult, TryRecvResult }
        open std.channels.mpmc as mpmc

        struct Item {
            id: Int
            deinit {
                println("item-drop:" ++ toString(self.id))
            }
        }

        struct SelfHolder {
            id: Int
            tx: single mut ptr mpmc.MpmcSender<single mut ptr SelfHolder>
            deinit {
                println("self-drop:" ++ toString(self.id))
            }
        }

        struct Signal {}
        struct DropSignal {
            deinit {
                println("zst-drop")
            }
        }

        @sideEffects(Channels.Send, Blocking)
        fn mpmcProducer(take tx: single mut ptr mpmc.MpmcSender<Int>, start: Int, count: Int) -> Int {
            var i := 0
            while i < count {
                match tx.send(start + i) {
                    SendResult.Sent => {}
                    SendResult.Disconnected(_) => { return -1 }
                }
                i := i + 1
            }
            return count
        }

        @sideEffects(Channels.Recv, Blocking)
        fn mpmcConsumer(take rx: single mut ptr mpmc.MpmcReceiver<Int>) -> Int {
            var sum := 0
            while true {
                match rx.recv() {
                    RecvResult.Value(v) => { sum := sum + v }
                    RecvResult.Closed => { return sum }
                }
            }
            return sum
        }

        @sideEffects(Channels.Recv, Blocking)
        fn recvOnceAndDrop(take rx: single mut ptr mpmc.MpmcReceiver<Int>) -> Int {
            match rx.recv() {
                RecvResult.Value(v) => { return v }
                RecvResult.Closed => { return -1 }
            }
        }

        @sideEffects(Channels.Send, Blocking)
        fn sendParked(take tx: single mut ptr mpmc.MpmcSender<Int>, val: Int) -> Int {
            match tx.send(val) {
                SendResult.Sent => { return -1 }
                SendResult.Disconnected(v) => { return v }
            }
        }

        @sideEffects(IO.Console, Channels, Threads, Blocking)
        fn main() {
            // 1. N:M fan-out / fan-in (3 producers, 4 consumers)
            let (tx, rx) := mpmc.bounded<Int>(4)
            var txs := mpmc.splitSender(take tx, 3)
            var rxs := mpmc.splitReceiver(take rx, 4)
            let t0 := txs.remove(0)
            let t1 := txs.remove(0)
            let t2 := txs.remove(0)
            let p0 := launch(invocation mpmcProducer(take t0, 1, 10))
            let p1 := launch(invocation mpmcProducer(take t1, 11, 10))
            let p2 := launch(invocation mpmcProducer(take t2, 21, 10))
            let r0 := rxs.remove(0)
            let r1 := rxs.remove(0)
            let r2 := rxs.remove(0)
            let r3 := rxs.remove(0)
            let c0 := launch(invocation mpmcConsumer(take r0))
            let c1 := launch(invocation mpmcConsumer(take r1))
            let c2 := launch(invocation mpmcConsumer(take r2))
            let c3 := launch(invocation mpmcConsumer(take r3))
            let _ := join(take p0)
            let _ := join(take p1)
            let _ := join(take p2)
            let total := join(take c0) + join(take c1) + join(take c2) + join(take c3)
            println("fan:" ++ toString(total))

            // 2. Partial receiver drop & rx.isClosed() while buffered
            let (ptx, prx1) := mpmc.bounded<Int>(4)
            let prx2 := prx1.clone()
            let _ := ptx.trySend(1)
            let _ := ptx.trySend(2)
            mpmc.closeReceiver(take prx1)
            println("txClosed:" ++ toString(ptx.isClosed()))
            mpmc.closeSender(take ptx)
            println("rxClosedBeforeDrain:" ++ toString(prx2.isClosed()))
            match prx2.recv() {
                RecvResult.Value(v) => { println("drain1:" ++ toString(v)) }
                RecvResult.Closed => { println("drain1:closed") }
            }
            match prx2.recv() {
                RecvResult.Value(v) => { println("drain2:" ++ toString(v)) }
                RecvResult.Closed => { println("drain2:closed") }
            }
            println("rxClosedAfterDrain:" ++ toString(prx2.isClosed()))

            // 3. Last receiver drop FIFO deinit
            {
                let (dtx, drx1) := mpmc.bounded<single mut ptr Item>(3)
                let drx2 := drx1.clone()
                let a: single mut ptr Item := Item(id: 1)
                let b: single mut ptr Item := Item(id: 2)
                let _ := dtx.trySend(take a)
                let _ := dtx.trySend(take b)
                mpmc.closeSender(take dtx)
                mpmc.closeReceiver(take drx1)
                println("after-first-drop")
                mpmc.closeReceiver(take drx2)
            }

            // 4. Drop-outside-lock self-referential sender reentrancy
            {
                let (htx, hrx) := mpmc.bounded<single mut ptr SelfHolder>(2)
                let nested := htx.clone()
                let h: single mut ptr SelfHolder := SelfHolder(id: 42, tx: take nested)
                let _ := htx.trySend(take h)
                mpmc.closeSender(take htx)
                mpmc.closeReceiver(take hrx)
                println("after-reentrant")
            }

            // 5. Rendezvous completed precedence & parked sender close
            let (rtx, rrx) := mpmc.rendezvous<Int>()
            let hr := launch(invocation recvOnceAndDrop(take rrx))
            match rtx.send(77) {
                SendResult.Sent => { println("rv:sent") }
                SendResult.Disconnected(_) => { println("rv:disc") }
            }
            println("rv:got:" ++ toString(join(take hr)))

            let (stx, srx) := mpmc.rendezvous<Int>()
            let hs := launch(invocation sendParked(take stx, 19))
            mpmc.closeReceiver(take srx)
            println("parked:" ++ toString(join(take hs)))

            // 6. Zero-sized empty structs
            let (ztx, zrx) := mpmc.bounded<Signal>(2)
            let _ := ztx.trySend(Signal())
            match zrx.tryRecv() {
                TryRecvResult.Value(_) => { println("zst:ok") }
                _ => { println("zst:bad") }
            }
            mpmc.closeSender(take ztx)
            mpmc.closeReceiver(take zrx)

            let (dztx, dzrx) := mpmc.bounded<DropSignal>(2)
            let _ := dztx.trySend(DropSignal())
            let _ := dztx.trySend(DropSignal())
            mpmc.closeSender(take dztx)
            mpmc.closeReceiver(take dzrx)
        }
        """
        try await assertMatchesVM(source)
    }

    // MARK: - Streaming Parallel Pipelines (`std.parallel.pipe`)

    private var pipeImports: String {
        """
        open std.parallel.pipe as pipe
        open std.channels { RecvResult, SendResult }
        open std.channels.mpmc as mpmc
        open std.channels.mpmc { MpmcSender, MpmcReceiver }
        open std.collections { Array }
        """ + "\n"
    }

    func testParallelPipeEndToEndAndStageWith() async throws {
        let source = pipeImports + """
        struct Schema {
            factor: Int
            offset: Int
        }

        @sideEffects(Contained)
        fn expand(x: Int) -> single mut ptr Array<Int> {
            var out: single mut ptr Array<Int> := Array<Int>()
            out.add(x)
            out.add(x * 10)
            return take out
        }

        @sideEffects(Pure)
        fn bump(x: Int) -> Int = x + 1

        @sideEffects(Pure)
        fn keepEven(x: Int) -> Optional<Int> {
            if x mod 2 == 0 {
                return Some(x)
            }
            return None
        }

        @sideEffects(Pure)
        fn applyPtr(x: Int, s: multiple const ptr Schema) -> Int = x * s.factor + s.offset

        @sideEffects(Pure)
        fn applyVal(x: Int, s: Schema) -> Int = x * s.factor + s.offset

        fn main() {
            var raw: single mut ptr Array<Int> := Array<Int>()
            var i := 1
            while i <= 4 {
                raw.add(i)
                i := i + 1
            }
            let r1 := take raw
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.flatMap(expand)
                |> pipe.stage(bump, workers: 4, ordered: true, buffer: 8)
                |> pipe.filterMap(keepEven, workers: 2, ordered: true)
                |> pipe.rebatch(batchSize: 2)
                |> pipe.collect()
            var sum1 := 0
            i := 0
            while i < r1.count() {
                sum1 := sum1 + r1.get(i)
                i := i + 1
            }
            println(std.convert.intToString(r1.count()) ++ ":" ++ std.convert.intToString(sum1))

            // Auto micro-batching + stage inline capture (multiple const ptr and Frozen struct)
            var nums: single mut ptr Array<Int> := Array<Int>()
            i := 1
            while i <= 600 {
                nums.add(i)
                i := i + 1
            }
            let ptrSchema: multiple const ptr Schema := Schema(factor: 2, offset: 1)
            let r2 := take nums
                |> pipe.from(buffer: 8, batchSize: 0)
                |> pipe.stage(fn [ptrSchema] (x) = applyPtr(x, ptrSchema), workers: 4, ordered: true)
                |> pipe.collect()
            println(std.convert.intToString(r2.get(0)) ++ "," ++ std.convert.intToString(r2.get(599)))

            var nums2: single mut ptr Array<Int> := Array<Int>()
            nums2.add(3)
            nums2.add(7)
            let valSchema := Schema(factor: 3, offset: 2)
            let r3 := take nums2
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(fn [valSchema] (x) = applyVal(x, valSchema), workers: 4, ordered: true)
                |> pipe.collect()
            println(std.convert.intToString(r3.get(0)) ++ "," ++ std.convert.intToString(r3.get(1)))
        }
        """
        try await assertMatchesVM(source)
    }

    func testParallelPipeOrderedDropsNonCopyableAndZST() async throws {
        let source = pipeImports + """
        struct DropZst {
            deinit {
                println("zst-drop")
            }
        }
        struct PlainRes {
            id: Int
            deinit {}
        }
        isolated object BoxedGraph {
            var value: Int
            @sideEffects(Pure)
            public fn init(value: Int) { self.value := value }
            @sideEffects(Pure)
            public fn get() -> Int = self.value
            @sideEffects(Contained)
            public mutating fn scale(k: Int) { self.value := self.value * k }
        }

        @sideEffects(Contained)
        fn variableStage(x: Int) -> Int {
            var spin := 0
            if x == 0 {
                while spin < 20000 {
                    spin := spin + 1
                }
            }
            return x
        }
        @sideEffects(Pure)
        fn keepMult3(x: Int) -> Optional<Int> {
            if x mod 3 == 0 { return Some(x) }
            return None
        }
        @sideEffects(Contained)
        fn expandEvens(x: Int) -> single mut ptr Array<Int> {
            var out: single mut ptr Array<Int> := Array<Int>()
            if x mod 2 == 0 {
                out.add(x)
                out.add(x + 100)
            }
            return take out
        }
        @sideEffects(Contained)
        fn bumpRes(take r: single mut ptr PlainRes) -> single mut ptr PlainRes {
            return take r
        }
        @sideEffects(Contained)
        fn readRes(take r: single mut ptr PlainRes) -> Int = r.id
        @sideEffects(Contained)
        fn scaleGraph(take g: single mut ptr BoxedGraph) -> Int {
            g.scale(3)
            return g.get()
        }
        @sideEffects(IO.Console)
        fn mapDropZst(take z: DropZst) -> Int = 1

        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            var i := 0
            while i < 24 {
                items.add(i)
                i := i + 1
            }
            let ord := take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(variableStage, workers: 4, ordered: true, buffer: 4)
                |> pipe.filterMap(keepMult3, workers: 4, ordered: true, buffer: 4)
                |> pipe.flatMap(expandEvens, workers: 4, ordered: true, buffer: 4)
                |> pipe.collect()
            var s := ""
            i := 0
            while i < ord.count() {
                if i > 0 { s := s ++ "," }
                s := s ++ std.convert.intToString(ord.get(i))
                i := i + 1
            }
            println(s)

            var rs: single mut ptr Array<single mut ptr PlainRes> := Array<single mut ptr PlainRes>()
            let r1: single mut ptr PlainRes := PlainRes(id: 5)
            let r2: single mut ptr PlainRes := PlainRes(id: 9)
            rs.add(take r1)
            rs.add(take r2)
            let rv := take rs
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(bumpRes, workers: 2, ordered: true)
                |> pipe.stage(readRes)
                |> pipe.collect()
            println(rv.get(0) + rv.get(1))

            var gs: single mut ptr Array<single mut ptr BoxedGraph> := Array<single mut ptr BoxedGraph>()
            let g1: single mut ptr BoxedGraph := BoxedGraph(value: 4)
            let g2: single mut ptr BoxedGraph := BoxedGraph(value: 6)
            gs.add(take g1)
            gs.add(take g2)
            let gv := take gs
                |> pipe.from(buffer: 4)
                |> pipe.stage(scaleGraph)
                |> pipe.collect()
            println(gv.get(0) + gv.get(1))

            var dzs: single mut ptr Array<DropZst> := Array<DropZst>()
            dzs.add(DropZst())
            dzs.add(DropZst())
            let dv := take dzs
                |> pipe.from(buffer: 4, batchSize: 16)
                |> pipe.stageIO(mapDropZst)
                |> pipe.collect()
            println(dv.count())
        }
        """
        try await assertMatchesVM(source)
    }

    func testParallelPipeTakeNToReceiverAndAbandonedDeinit() async throws {
        let source = pipeImports + """
        @sideEffects(Pure)
        fn idInt(x: Int) -> Int = x
        @sideEffects(Pure)
        fn mul10(x: Int) -> Int = x * 10
        @sideEffects(Pure)
        fn boom(x: Int) -> Int {
            if x == 1 { panic("abandoned-boom") }
            return x
        }

        fn buildAndAbandon() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(0)
            a.add(1)
            a.add(2)
            let _ := take a |> pipe.from(buffer: 4, batchSize: 1) |> pipe.stage(boom, workers: 2)
        }

        fn main() {
            var many: single mut ptr Array<Int> := Array<Int>()
            var i := 0
            while i < 50 {
                many.add(i)
                i := i + 1
            }
            let first5 := take many
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(idInt, workers: 2, ordered: true)
                |> pipe.takeN(count: 5)
            println(std.convert.intToString(first5.count()) ++ ":" ++ std.convert.intToString(first5.get(4)))

            var z: single mut ptr Array<Int> := Array<Int>()
            z.add(1)
            let empty := take z |> pipe.from(buffer: 4, batchSize: 1) |> pipe.takeN(count: 0)
            println(empty.count())

            let (extTx, extRx) := mpmc.bounded<Int>(4)
            let _ := extTx.trySend(10)
            let _ := extTx.trySend(20)
            let _ := extTx.trySend(30)
            let got := take extRx
                |> pipe.fromReceiver(buffer: 4)
                |> pipe.stage(idInt)
                |> pipe.takeN(count: 3)
            println(got.get(0) + got.get(1) + got.get(2))
            mpmc.closeSender(take extTx)

            let (inTx, inRx) := mpmc.bounded<Int>(8)
            let _ := inTx.trySend(1)
            let _ := inTx.trySend(2)
            let _ := inTx.trySend(3)
            mpmc.closeSender(take inTx)
            let outRx := take inRx
                |> pipe.fromReceiver(buffer: 4)
                |> pipe.stage(mul10, workers: 2, ordered: true)
                |> pipe.toReceiver(buffer: 4)
            var sum := 0
            while true {
                match outRx.recv() {
                    RecvResult.Value(v) => { sum := sum + v }
                    RecvResult.Closed => { break }
                }
            }
            println(sum)

            let (openTx, openRx) := mpmc.bounded<Int>(4)
            let cancelRx := take openRx
                |> pipe.fromReceiver(buffer: 4)
                |> pipe.stage(mul10)
                |> pipe.toReceiver(buffer: 4)
            mpmc.closeReceiver(take cancelRx)
            mpmc.closeSender(take openTx)
            println("cancelled-ok")

            buildAndAbandon()
            println("survived")
        }
        """
        try await assertMatchesVM(source)
    }

    func testParallelPipeTrapPropagationAndSinkTrap() async throws {
        let stageTrap = pipeImports + """
        @sideEffects(Pure)
        fn explode(x: Int) -> Int {
            if x == 2 { panic("stage-boom") }
            return x
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(1)
            a.add(2)
            a.add(3)
            let _ := take a |> pipe.from(buffer: 4, batchSize: 1) |> pipe.stage(explode, workers: 2) |> pipe.collect()
        }
        """
        try await assertTrapsLikeVM(stageTrap, expectedStderrContains: "stage-boom")

        let flatMapTrap = pipeImports + """
        @sideEffects(Contained)
        fn badExpand(x: Int) -> single mut ptr Array<Int> {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(x)
            let _ := a.get(5)
            return take a
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(1)
            let _ := take a |> pipe.from(buffer: 4, batchSize: 1) |> pipe.flatMap(badExpand) |> pipe.takeN(count: 1)
        }
        """
        try await assertTrapsLikeVM(flatMapTrap, expectedStderrContains: "bounds")

        let stageIOTrap = pipeImports + """
        @sideEffects(IO.Console)
        fn badIO(x: Int) -> Int { panic("io-boom") }
        @sideEffects(IO.Console)
        fn noop(x: Int) {}
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(1)
            take a |> pipe.from(buffer: 4, batchSize: 1) |> pipe.stageIO(badIO) |> pipe.forEach(noop)
        }
        """
        try await assertTrapsLikeVM(stageIOTrap, expectedStderrContains: "io-boom")

        let sinkTrap = pipeImports + """
        @sideEffects(Pure)
        fn id(x: Int) -> Int = x
        @sideEffects(IO.Console)
        fn badSink(x: Int) {
            if x == 2 { panic("sink-boom") }
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(1)
            a.add(2)
            a.add(3)
            a.add(4)
            take a |> pipe.from(buffer: 2, batchSize: 1) |> pipe.stage(id, workers: 2) |> pipe.forEach(badSink)
        }
        """
        try await assertTrapsLikeVM(sinkTrap, expectedStderrContains: "sink-boom")
    }

    // MARK: - std.parallel Core & Layers 1–2 Differential Tests

    private var parallelImports: String {
        """
        open std.parallel
        open std.collections { Array, FixedArray }
        """ + "\n"
    }

    func testParallelCoreOffloadCollectAndPendingDrop() async throws {
        let source = parallelImports + """
        struct Work { n: Int }

        @sideEffects(Contained)
        fn squareWork(take w: single mut ptr Work) -> Int = w.n * w.n

        @sideEffects(Pure)
        fn maybeTrap(x: Int) -> Int {
            if x < 0 { panic("dropped-trap") }
            return x * 10
        }

        fn main() {
            var w: single mut ptr Work := Work(n: 9)
            let p := offload(invocation squareWork(take w))
            println(collect(take p))

            {
                let _ := offload(invocation maybeTrap(5))
                let _ := offload(invocation maybeTrap(-1))
            }
            println("drop-ok")
        }
        """
        try await assertMatchesVM(source)
    }

    func testParallelLayer1Join2To4AndCollectAll() async throws {
        let source = parallelImports + """
        struct Item { id: Int }
        struct Config { base: Int }

        @sideEffects(Pure)
        fn addCfg(cfg: multiple const ptr Config, x: Int) -> Int = cfg.base + x

        @sideEffects(Contained)
        fn makeItem(id: Int) -> single mut ptr Item = Item(id: id)

        @sideEffects(Pure)
        fn heavy(x: Int) -> Int = x * 10 + 1

        @sideEffects(Pure)
        fn ctPair(a: Int, b: Int) -> Int {
            let (x, y) := join2(invocation heavy(a), invocation heavy(b))
            let p := offload(invocation heavy(x + y))
            return collect(take p)
        }

        fn main() {
            let cfg: multiple const ptr Config := Config(base: 100)
            let (a, b) := join2(invocation addCfg(cfg, 7), invocation makeItem(42))
            println(a)
            println(b.id)

            let (c, d, e) := join3(invocation heavy(1), invocation heavy(2), invocation heavy(3))
            println(c + d + e)

            let (w, x, y, z) := join4(
                invocation addCfg(cfg, 1),
                invocation makeItem(5),
                invocation heavy(2),
                invocation addCfg(cfg, 9)
            )
            println(w + x.id + y + z)

            let seeds: Array<Int> := [1, 2, 3, 4]
            let handles: single mut ptr Array<single const ptr Pending<Int>> := []
            for s in seeds {
                handles.add(offload(invocation heavy(s)))
            }
            println(collectAll(take handles))

            let empty := collectAll<Int>([])
            println(empty.count())

            let lit := collectAll([
                offload(invocation heavy(5)),
                offload(invocation heavy(6))
            ])
            println(lit)

            let items := collectAll([
                offload(invocation makeItem(10)),
                offload(invocation makeItem(20))
            ])
            println(items.at(0).id + items.at(1).id)
            println(comptime ctPair(2, 3))
        }
        """
        try await assertMatchesVM(source)
    }

    func testParallelLayer1TrapDeterminism() async throws {
        let joinTrap = parallelImports + """
        @sideEffects(Pure)
        fn trapA() -> Int {
            var z := 0
            if z == 0 { panic("join-trap-A") }
            return 1
        }
        @sideEffects(Pure)
        fn trapB() -> Int {
            var z := 0
            if z == 0 { panic("join-trap-B") }
            return 2
        }
        fn main() {
            let (a, b) := join2(invocation trapA(), invocation trapB())
            println(a + b)
        }
        """
        try await assertTrapsLikeVM(joinTrap, expectedStderrContains: "join-trap-A")

        let collectAllTrap = parallelImports + """
        @sideEffects(Pure)
        fn maybeFail(id: Int) -> Int {
            if id == 1 { panic("collect-fail-1") }
            if id == 2 { panic("collect-fail-2") }
            return id
        }
        fn main() {
            let handles: single mut ptr Array<single const ptr Pending<Int>> := [
                offload(invocation maybeFail(0)),
                offload(invocation maybeFail(1)),
                offload(invocation maybeFail(2)),
                offload(invocation maybeFail(3))
            ]
            let _ := collectAll(take handles)
        }
        """
        try await assertTrapsLikeVM(collectAllTrap, expectedStderrContains: "collect-fail-1")
    }

    func testParallelLayer2SlicesFoldNestingAndNonCopyables() async throws {
        let source = parallelImports + """
        struct Acc { total: Int }
        struct ScaleCfg { mul: Int, add: Int }
        struct BigTable { bias: Int }

        isolated object Cell {
            var v: Int
            @sideEffects(Contained)
            public fn init(v: Int) { self.v := v }
            @sideEffects(Contained)
            public mutating fn scale(k: Int) { self.v := self.v * k }
            @sideEffects(Pure)
            public fn get() -> Int = self.v
        }

        @sideEffects(Pure)
        fn chunkLen(c: local Slice<Int>) -> Int = c.count()

        @sideEffects(Pure)
        fn sumFloatChunk(c: local Slice<Float64>) -> Float64 {
            var total := 0.0
            for view x in c {
                total := total * 1.0000001 + x
            }
            return total
        }

        @sideEffects(Pure)
        fn combineFloat(a: Float64, b: Float64) -> Float64 = (a * 1.0000001) + b

        @sideEffects(Pure)
        fn parallelSum(nums: Array<Float64>) -> Float64 {
            return foldChunks(nums.asSlice(), initial: 0.0, mapChunk: sumFloatChunk, combine: combineFloat, parts: 4)
        }

        @sideEffects(Contained)
        fn sumToBox(chunk: local Slice<Int>) -> single mut ptr Acc {
            var t := 0
            for view x in chunk { t := t + x }
            return Acc(total: t)
        }

        @sideEffects(Contained)
        fn combineBox(take a: single mut ptr Acc, take b: single mut ptr Acc) -> single mut ptr Acc {
            a.total := a.total + b.total
            return take a
        }

        @sideEffects(Pure)
        fn sumWithBias(chunk: local Slice<Int>, tbl: multiple const ptr BigTable) -> Int {
            var t := 0
            for view x in chunk { t := t + x + tbl.bias }
            return t
        }

        @sideEffects(Pure)
        fn addInt(a: Int, b: Int) -> Int = a + b

        @sideEffects(Pure)
        fn applyCfg(x: view Int, cfg: ScaleCfg) -> Int = (x * cfg.mul) + cfg.add

        @sideEffects(Contained)
        fn scaleChunk(chunk: mut MutSlice<Float64>, factor: Float64) {
            for mut x in chunk {
                x := x * factor
            }
        }

        @sideEffects(Contained)
        fn doubleElem(x: mut Int) {
            x := x * 2
        }

        @sideEffects(Contained)
        fn scaleCell(c: mut Cell) {
            c.scale(3)
        }

        @sideEffects(Pure)
        fn innerSquare(x: view Int) -> Int = x * x

        @sideEffects(Pure)
        fn outerMapRow(row: view Array<Int>) -> Int {
            let sq := map(row.asSlice(), innerSquare, parts: 3)
            var s := 0
            for v in sq { s := s + v }
            return s
        }

        @sideEffects(Pure)
        fn fibStep(n: Int) -> Int = n * n

        @sideEffects(Contained)
        fn nestedJoin(x: view Int) -> Int {
            let v := Int(x)
            let (a, b) := join2(invocation fibStep(v), invocation fibStep(v + 1))
            return a + b
        }

        fn main() {
            let empty: Array<Int> := []
            println(mapChunks(empty.asSlice(), chunkLen, parts: 4))
            let ten: Array<Int> := [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
            println(mapChunks(ten.asSlice(), chunkLen, parts: 4))

            let fs: Array<Float64> := [1.0, 1.0e16, 1.0, -1.0e16, 0.5, 0.25, 0.125, 0.0625]
            let runtimeRes := parallelSum(fs)
            let comptimeRes := comptime parallelSum([1.0, 1.0e16, 1.0, -1.0e16, 0.5, 0.25, 0.125, 0.0625])
            println(runtimeRes == comptimeRes)

            let xs: Array<Int> := [1, 2, 3, 4, 5, 6]
            let initAcc: single mut ptr Acc := Acc(total: 100)
            let acc := foldChunks(xs.asSlice(), initial: take initAcc, mapChunk: sumToBox, combine: combineBox, parts: 3)
            println(acc.total)

            let tbl: multiple const ptr BigTable := BigTable(bias: 10)
            println(foldChunks(xs.asSlice(), initial: 0, mapChunk: fn [tbl] (chunk) = sumWithBias(chunk, tbl), combine: addInt, parts: 3))

            let cfg := ScaleCfg(mul: 10, add: 1)
            println(map(xs.asSlice(), fn [cfg] (x) = applyCfg(x, cfg)))

            var fnums: Array<Float64> := [1.0, 2.0, 3.0, 4.0, 5.0]
            {
                var ms := fnums.asMutSlice()
                let scale := 2.0
                forEachChunkMut(mut ms, fn [scale] (chunk) = scaleChunk(chunk, scale), parts: 3)
            }
            println(fnums)

            var subNums: Array<Int> := [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
            {
                var sub := subNums.mutSlice(2, 8)
                forEachMut(mut sub, doubleElem)
            }
            println(subNums)

            var fixed: FixedArray<Int, 4> := [10, 20, 30, 40]
            {
                var fms := fixed.asMutSlice()
                forEachMut(mut fms, doubleElem, parts: 2)
            }
            println(fixed)

            var cells: Array<Cell> := [Cell(2), Cell(5), Cell(7)]
            {
                var cms := cells.asMutSlice()
                forEachMut(mut cms, scaleCell, parts: 2)
            }
            println(cells.at(0).get() + cells.at(1).get() + cells.at(2).get())

            let grid: Array<Array<Int>> := [[1, 2, 3], [4, 5, 6], [7, 8, 9]]
            println(map(grid.asSlice(), outerMapRow, parts: 3))
            println(map(xs.asSlice(), nestedJoin, parts: 6))
        }
        """
        try await assertMatchesVM(source)
    }

    func testParallelLayer2TrapsAndPartsValidation() async throws {
        let mapTrap = parallelImports + """
        @sideEffects(Pure)
        fn boom(x: view Int) -> Int {
            let v := Int(x)
            if v == 1 { panic("scoped-fail-1") }
            if v == 2 { panic("scoped-fail-2") }
            return v * 10
        }
        fn main() {
            let xs: Array<Int> := [0, 1, 2, 3]
            let _ := map(xs.asSlice(), boom, parts: 4)
        }
        """
        try await assertTrapsLikeVM(mapTrap, expectedStderrContains: "scoped-fail-1")

        let chunkPartsZero = parallelImports + """
        @sideEffects(Pure) fn len(c: local Slice<Int>) -> Int = c.count()
        fn main() {
            let xs: Array<Int> := [1, 2, 3]
            let _ := mapChunks(xs.asSlice(), len, parts: 0)
        }
        """
        try await assertTrapsLikeVM(chunkPartsZero, expectedStderrContains: "parts must be >= 1")

        let mapPartsNeg = parallelImports + """
        @sideEffects(Pure) fn f(x: view Int) -> Int = Int(x)
        fn main() {
            let xs: Array<Int> := [1, 2, 3]
            let _ := map(xs.asSlice(), f, parts: -1)
        }
        """
        try await assertTrapsLikeVM(mapPartsNeg, expectedStderrContains: "parts must be >= 0")
    }
}
