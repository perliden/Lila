import XCTest
@testable import LilaCompiler

final class PurityDispatchAndStrictnessTests: LilaTestCase {
    // MARK: - 1. `@sideEffects(Pure)` & `@forbidSideEffects(...)`

    func testRUN_pureLocalIterAndForbidSideEffectsOnSynchronizedAndMain() async throws {
        let source = """
        struct Box { v: Int }
        @sideEffects(Pure)
        fn sumLocal(n: Int) -> Int {
            var arr := [Box(v: 1), Box(v: 2), Box(v: n)]
            var acc := 0
            for item in arr.iter() {
                acc := acc + item.v
            }
            return acc
        }

        @forbidSideEffects(Globals, Blocking, Threads, Sync)
        synchronized object SafeCounter {
            var c: Int := 0
            public mutating fn inc() -> Int {
                self.c := self.c + 1
                return self.c
            }
        }

        @forbidSideEffects(Globals)
        fn main() {
            let sc := SafeCounter()
            println(sumLocal(4) + sc.inc())
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "8\n")
    }

    func testNEG_pureCompositeMutLocalParamExternalIterAndForbidPlacements() {
        // Regression: composite mutable-local parameter `(mut Int, Int)` in `@sideEffects(Pure)`
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Pure)
        fn bad(p: (mut Int, Int)) -> Int {
            let (m, n) := p
            m := 99
            return n
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // Regression: `Optional<mut Int>` in `@sideEffects(Pure)`
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Pure)
        fn bad(o: Optional<mut Int>) -> Int {
            match o {
                Some(m) => { m := 99 }
                None => {}
            }
            return 0
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // `paramArr.iter()` inside `@sideEffects(Pure)` rejected
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Pure)
        fn bad(arr: Array<Int>) -> Int {
            var s := 0
            for item in arr.iter() {
                s := s + item
            }
            return s
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // `struct` `deinit` in `@sideEffects(Pure)` conservatively rejected
        SoundnessTestSupport.assertCompileError("""
        struct CleanStruct { x: Int, deinit {} }
        @sideEffects(Pure)
        fn bad() -> Int {
            let s := CleanStruct(x: 1)
            return s.x
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // Invalid `@forbidSideEffects` on concrete `fn`
        SoundnessTestSupport.assertParseError("""
        @forbidSideEffects(Globals)
        fn bad() {}
        fn main() {}
        """, messageContaining: "forbidSideEffects")

        // `@forbidSideEffects(none)` parse error
        SoundnessTestSupport.assertParseError("""
        @forbidSideEffects(none)
        fn main() {}
        """, messageContaining: "none")
    }

    // MARK: - 2. `for` loop dispatch & ambiguity guard

    func testRUN_forVarResolvesDualConformanceAndRangeBoundsNoOverflow() async throws {
        let source = """
        object Dual implements Iterator<Int>, Contiguous<Int> {
            var data: Array<Int>
            var idx: Int := 0
            public fn init() {
                self.data := [10, 20]
                self.idx := 0
            }
            @sideEffects(Pure)
            public fn count() -> Int = self.data.count()
            @lifetime(self)
            @sideEffects(Pure)
            public fn asSlice() -> local Slice<Int> = self.data.asSlice()
            @lifetime(self)
            @sideEffects(Pure)
            public fn at(index: Int) -> view Int = self.data.at(index)
            @lifetime(self)
            @sideEffects(Pure)
            public fn splitAt(mid: Int) -> (local Slice<Int>, local Slice<Int>) = self.data.splitAt(mid)
            @sideEffects(Contained)
            public mutating fn next() -> Optional<Int> {
                if self.idx >= self.data.count() { return None }
                let v := self.data[self.idx]
                self.idx := self.idx + 1
                return Some(v)
            }
        }

        fn main() {
            var sum := 0
            for var x in Dual() {
                x := x + 1
                sum := sum + x
            }
            println(sum)

            var edge := 0
            for i in (9223372036854775806..9223372036854775807) {
                edge := edge + 1
                let _ := i
            }
            println(edge)

            var empty := 0
            for i in 5..1 { empty := empty + i }
            for i in 5..<5 { empty := empty + i }
            println(empty)
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "32\n2\n0\n")
    }

    func testNEG_dualConformanceAmbiguityAndForbiddenForForms() {
        SoundnessTestSupport.assertCompileError("""
        object Dual implements Iterator<Int>, Contiguous<Int> {
            var data: Array<Int>
            var idx: Int := 0
            public fn init() { self.data := [1]; self.idx := 0 }
            @sideEffects(Pure) public fn count() -> Int = self.data.count()
            @lifetime(self) @sideEffects(Pure) public fn asSlice() -> local Slice<Int> = self.data.asSlice()
            @lifetime(self) @sideEffects(Pure) public fn at(index: Int) -> view Int = self.data.at(index)
            @lifetime(self) @sideEffects(Pure) public fn splitAt(mid: Int) -> (local Slice<Int>, local Slice<Int>) = self.data.splitAt(mid)
            @sideEffects(Contained) public mutating fn next() -> Optional<Int> = None
        }
        fn main() {
            for x in Dual() { let _ := x }
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("ambig"), msg)
        }

        // `for var (a, b)` rejected
        SoundnessTestSupport.assertParseError("""
        fn main() {
            let ps := [(1, 2)]
            for var (a, b) in ps {}
        }
        """, messageContaining: "var")
    }

    // MARK: - 3. `Debug.println` (debug & release) & `@strictness(laborious)`

    func testRUN_debugPrintlnBorrowsSingleAndMutAndStripsInRelease() async throws {
        // Regression: Debug.println(p) on single mut ptr and Debug.println(m) on mut Int work read-only
        let debugSource = """
        struct Box { v: Int }
        @sideEffects(Pure)
        fn pureProbe(p: view (single mut ptr Box), m: view Box) {
            Debug.println(p)
            Debug.println(m)
        }

        fn main() {
            let p: single mut ptr Box := Box(v: 42)
            var n := Box(v: 7)
            {
                let m: mut Box := mut n
                Debug.println(m)
            }
            Debug.println(p)
            pureProbe(p, n)
            println(p.v + n.v)
        }
        """
        let debugRes = try await SoundnessTestSupport.runAndVerify(debugSource, buildMode: .debug)
        XCTAssertEqual(debugRes.stdout, "49\n")
        XCTAssertTrue(debugRes.stderr.contains("42") && debugRes.stderr.contains("7"), "stderr: \(debugRes.stderr)")

        // Release mode: warns `[debugPrintInRelease]`, strips side-effecting argument evaluation at runtime
        let releaseSource = """
        @sideEffects(IO.Console, Blocking)
        fn sideEffect() -> String {
            println("RAN_ARG")
            return "dbg"
        }

        fn main() {
            Debug.println(sideEffect())
            println("ok")
        }
        """
        let releaseRes = try await SoundnessTestSupport.runAndVerify(releaseSource, buildMode: .release)
        XCTAssertEqual(releaseRes.stdout, "ok\n")
        XCTAssertEqual(releaseRes.stderr, "")
        XCTAssertTrue(releaseRes.warnings.contains { $0.message.contains("[debugPrintInRelease]") }, "warnings: \(releaseRes.warnings)")
    }

    func testNEG_debugPrintlnRejectsTakeAndMutMarkersAndStrictnessLaborious() {
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            let p: single mut ptr Int := 1
            Debug.println(take p)
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // @strictness(laborious) missingSideEffects on `= expr`
        SoundnessTestSupport.assertCompileError("""
        fn add(a: Int, b: Int) -> Int = a + b
        fn main() {}
        """, strictness: .laborious) { err in
            guard case .strictnessMissingSideEffects = err.kind else {
                return XCTFail("Expected strictnessMissingSideEffects, got \(err)")
            }
        }

        // @strictness(laborious) unexaminedResult
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Pure)
        fn make() -> Result<Int, String> = Ok(1)
        @sideEffects(Pure)
        fn bad() -> Int {
            let _ := make()
            return 0
        }
        fn main() {}
        """, strictness: .laborious) { err in
            guard case .strictnessUnexaminedResult = err.kind else {
                return XCTFail("Expected strictnessUnexaminedResult, got \(err)")
            }
        }

        // @strictness(laborious) implicitNewtypeConversion
        SoundnessTestSupport.assertCompileError("""
        newtype UserID = Int
        @sideEffects(Pure)
        fn f(id: UserID) -> Int = id
        fn main() {}
        """, strictness: .laborious) { err in
            guard case .strictnessImplicitNewtypeConversion = err.kind else {
                return XCTFail("Expected strictnessImplicitNewtypeConversion, got \(err)")
            }
        }
    }

    func testPOS_bareMutOverwriteConsumesResultUnderLaborious() throws {
        let source = """
        @sideEffects(Pure)
        fn make() -> Result<Int, String> = Ok(1)
        @sideEffects(Contained)
        fn sink(m: mut Result<Int, String>) {
            let r := make()
            m := r
        }
        @sideEffects(Contained)
        fn main() {
            var dst: Result<Int, String> := Err("init")
            sink(mut dst)
        }
        """
        _ = try SoundnessTestSupport.compileAndVerifyIR(source, strictness: .laborious)
    }
}
