import XCTest
@testable import LilaCompiler

final class LilaPureReadConditionsAndStateEffectsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    private func assertPureReadViolation(
        _ source: String,
        contains expectedFragments: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertCompileError(source, file: file, line: line) { err in
            guard case .pureReadConditionViolation(let msg) = err.kind else {
                XCTFail("expected pureReadConditionViolation, got \(err)", file: file, line: line)
                return
            }
            for frag in expectedFragments {
                XCTAssertTrue(
                    msg.contains(frag),
                    "expected diagnostic '\(msg)' to contain '\(frag)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - Part 1: Hierarchical State.Read & State.Write

    func testStateReadAndStateWriteAcceptedOperations() async throws {
        let source = """
        @sideEffects(Contained)
        object Box {
            public var x: Int
            public fn init(x: Int) { self.x := x }
            public fn getX() -> Int = self.x
            public mutating fn setX(v: Int) { self.x := v }
        }

        var gCount: Int := 10
        var gArr: Array<Int> := [1, 2, 3]
        var gBoxes: Array<Box> := [Box(x: 1), Box(x: 2)]
        var gBox: Box := Box(x: 5)
        var gOpt: Optional<Int> := Some(7)
        var gSlot: Optional<single mut ptr Box> := Some(Box(x: 42))
        var gPtr: single mut ptr Box := Box(x: 9)
        let kPtr: single mut ptr Box := Box(x: 100)

        @sideEffects(Globals.Read)
        fn inspectGlobals() -> Int {
            var sum := gCount + gBox.getX() + gPtr.getX()
            let win := gArr.slice(0, 2)
            for view b in gBoxes {
                sum := sum + b.getX()
            }
            for item in gArr {
                sum := sum + item
            }
            match gOpt {
                Some(v) => { sum := sum + v }
                None => {}
            }
            return sum + win.count()
        }

        @sideEffects(Globals.Write)
        fn resetCount() {
            gCount := 0
        }

        @sideEffects(Globals)
        fn bumpLetSingleMutPtr() {
            kPtr.setX(101)
            kPtr.x := 102
        }

        @sideEffects(Globals.Read, Globals.Write)
        fn mutateWithReadAndWrite() -> Int {
            gCount := gCount + 1
            gArr.add(4)
            gBox.x := 8
            gArr[0] := 99
            let moved := take gPtr
            gPtr := take moved
            let extracted := take gSlot
            match extracted {
                Some(b) => { return b.x + gCount + gArr.count() + gBox.x }
                None => { return -1 }
            }
        }

        @sideEffects(Globals)
        fn mutateWithParentState(take arg: single mut ptr Box) -> Int {
            gCount := gCount + 5
            gArr.add(arg.x)
            return gCount + gArr.count()
        }

        @sideEffects(Contained)
        fn readViaView(arr: Array<Int>) -> Int = arr.count()
        @sideEffects(Contained)
        fn mutViaArg(arr: mut Array<Int>) { arr.add(77) }

        @sideEffects(Globals.Read, Globals.Write)
        fn testMutArg() -> Int {
            mutViaArg(mut gArr)
            return gArr.count()
        }

        @sideEffects(Globals)
        fn callReadFromParent() -> Int = inspectGlobals()

        fn main() {
            println(kPtr.getX())
            println(inspectGlobals())
            resetCount()
            println(gCount)
            bumpLetSingleMutPtr()
            println(kPtr.getX())
            println(mutateWithReadAndWrite())
            println(testMutArg())
            println(mutateWithParentState(Box(x: 11)))
            println(callReadFromParent())
            println(readViaView(gArr))
        }
        """
        let out = try await run(source)
        // kPtr: 100
        // inspectGlobals: 10 + 5 + 9 + (1+2) + (1+2+3) + 7 + 2 = 42
        // resetCount -> 0
        // kPtr -> 102
        // mutateWithReadAndWrite: 42 + 1 + 4 + 8 = 55
        // testMutArg: gArr count 5
        // mutateWithParentState: gCount=6, gArr count=6 -> 12
        // callReadFromParent: 6 + 8 + 9 + (1+2) + (99+2+3+4+77+11) + 7 + 2 = 23 + 3 + 196 + 9 = 231
        // readViaView: 6
        XCTAssertEqual(out, "100\n42\n0\n102\n55\n5\n12\n231\n6\n")
    }

    func testStateReadAndStateWriteSubtypingAndInvocations() async throws {
        let validSubtyping = """
        var gVal: Int := 7

        @sideEffects(Globals.Read)
        fn readG() -> Int = gVal

        @sideEffects(Globals.Write)
        fn writeG() { gVal := 12 }

        @sideEffects(Globals)
        fn applyWithState(f: @sideEffects(Globals) () -> Int) -> Int = f()

        @sideEffects(Globals.Read, Globals.Write)
        fn applyWithPair(f: @sideEffects(Globals.Read, Globals.Write) () -> Int) -> Int = f()

        @sideEffects(Globals)
        fn runInv(take inv: single const ptr @sideEffects(Globals) Invocation<Int>) -> Int = execute(take inv)

        @sideEffects(IO.Console, Blocking, Globals)
        fn main() {
            println(applyWithState(readG))
            println(applyWithPair(readG))
            let fnState: @sideEffects(Globals) () -> Int := readG
            println(fnState())
            let inv: single const ptr @sideEffects(Globals) Invocation<Int> := invocation readG()
            println(runInv(take inv))
            writeG()
            println(readG())
        }
        """
        try await assertEqualAsync(try await run(validSubtyping), "7\n7\n7\n7\n12\n")

        // Globals.Write function cannot satisfy @sideEffects(Globals.Read) function type
        let writeIntoReadRejected = """
        var gVal: Int := 0
        @sideEffects(Globals.Write)
        fn writeG() -> Int {
            gVal := 1
            return 1
        }
        @sideEffects(Globals.Read)
        fn takeRead(f: @sideEffects(Globals.Read) () -> Int) -> Int = f()
        fn main() {
            println(takeRead(writeG))
        }
        """
        await assertCompileError(writeIntoReadRejected) { err in
            guard case .typeMismatch = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }

        // Globals.Read function cannot satisfy @sideEffects(Globals.Write) function type
        let readIntoWriteRejected = """
        var gVal: Int := 0
        @sideEffects(Globals.Read)
        fn readG() -> Int = gVal
        @sideEffects(Globals.Write)
        fn takeWrite(f: @sideEffects(Globals.Write) () -> Int) -> Int = f()
        fn main() {
            println(takeWrite(readG))
        }
        """
        await assertCompileError(readIntoWriteRejected) { err in
            guard case .typeMismatch = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }
    }

    func testStateReadAndStateWriteRejectedCrossOperations() async throws {
        // Globals.Read cannot write, mutate fields, call mutating methods, pass mut, for mut, or take
        let stateReadRejections = [
            "var g: Int := 0\n@sideEffects(Globals.Read) fn bad() { g := 1 }\nfn main() {}",
            "struct S { x: Int }\nvar g: S := S(x: 0)\n@sideEffects(Globals.Read) fn bad() { g.x := 1 }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Read) fn bad() { g[0] := 2 }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Read) fn bad() { g.add(2) }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Contained) fn touch(a: mut Array<Int>) {}\n@sideEffects(Globals.Read) fn bad() { touch(mut g) }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Read) fn bad() { for mut x in g {} }\nfn main() {}",
            "object B { public let v: Int }\nvar g: single mut ptr B := B(v: 1)\n@sideEffects(Contained) fn eat(take p: single mut ptr B) {}\n@sideEffects(Globals.Read) fn bad() { eat(take g) }\nfn main() {}",
            "object B { public let v: Int }\nvar g: Optional<single mut ptr B> := Some(B(v: 1))\n@sideEffects(Globals.Read) fn bad() { let _ := take g }\nfn main() {}",
            "@sideEffects(Contained) object B { public var v: Int\npublic mutating fn inc() { self.v := self.v + 1 } }\nlet g: single mut ptr B := B(v: 1)\n@sideEffects(Globals.Read) fn bad() { g.inc() }\nfn main() {}",
        ]
        for src in stateReadRejections {
            await assertCompileError(src) { err in
                guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                    XCTFail("expected sideEffectNotPermitted for Globals.Read violation, got \(err) in:\n\(src)")
                    return
                }
                XCTAssertTrue(req == "Globals.Write" || req == "Globals", "expected Globals.Write or Globals in '\(req)'")
                XCTAssertEqual(allowed, "Globals.Read")
            }
        }

        // Globals.Write cannot read, read-modify-write, call mutating methods, pass mut, for mut, or take
        let stateWriteRejections = [
            "var g: Int := 0\n@sideEffects(Globals.Write) fn bad() -> Int = g\nfn main() {}",
            "var g: Int := 0\n@sideEffects(Globals.Write) fn bad() { g := g + 1 }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Write) fn bad() { g.add(2) }\nfn main() {}",
            "struct S { x: Int }\nvar g: S := S(x: 0)\n@sideEffects(Globals.Write) fn bad() { g.x := 1 }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Contained) fn touch(a: mut Array<Int>) {}\n@sideEffects(Globals.Write) fn bad() { touch(mut g) }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Write) fn bad() { for mut x in g {} }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Write) fn bad() { for mut x in g.iterMut() {} }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Write) fn bad() { g[0] := 2 }\nfn main() {}",
            "var g: Array<Int> := [1]\n@sideEffects(Globals.Write) fn bad() { let m: mut Array<Int> := mut g }\nfn main() {}",
            "struct S { x: Array<Int> }\nvar g: S := S(x: [1])\n@sideEffects(Contained) fn touch(a: mut Array<Int>) {}\n@sideEffects(Globals.Write) fn bad() { touch(mut g.x) }\nfn main() {}",
            "object B { public let v: Int }\nvar g: Optional<single mut ptr B> := Some(B(v: 1))\n@sideEffects(Globals.Write) fn bad() { let _ := take g }\nfn main() {}",
        ]
        for src in stateWriteRejections {
            await assertCompileError(src) { err in
                guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                    XCTFail("expected sideEffectNotPermitted for Globals.Write violation, got \(err) in:\n\(src)")
                    return
                }
                XCTAssertTrue(req == "Globals.Read" || req == "Globals", "expected Globals.Read or Globals in '\(req)'")
                XCTAssertEqual(allowed, "Globals.Write")
            }
        }

        // let global single mut ptr rejected in @sideEffects(Contained) and @sideEffects(Pure)
        let letSingleMutNoState = """
        @sideEffects(Contained)
        object B {
            public var v: Int
            public mutating fn inc() { self.v := self.v + 1 }
        }
        let g: single mut ptr B := B(v: 0)
        fn bad() { g.inc() }
        fn main() {}
        """
        await assertCompileError(letSingleMutNoState) { err in
            guard case .sideEffectNotPermitted(_, let req, _) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertTrue(req.contains("Globals"), "expected Globals in \(req)")
        }
    }

    func testPuritySynchronizedComptimeThreadsAndReflectWithStateHierarchy() async throws {
        // @sideEffects(Pure), synchronized object, and comptime reject mutable var globals
        let pureReadRejected = "var g: Int := 0\n@sideEffects(Pure) fn f() -> Int = g\nfn main() {}"
        await assertCompileError(pureReadRejected) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        let syncReadRejected = """
        var g: Int := 0
        @sideEffects(Contained)
        synchronized object S {
            isolated var v: Int := 0
            public fn readG() -> Int = g
        }
        fn main() {}
        """
        await assertCompileError(syncReadRejected) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }

        let comptimeReadRejected = "var g: Int := 0\nlet x := comptime g\nfn main() {}"
        await assertCompileError(comptimeReadRejected) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }

        // std.threads.launch rejects Globals, Globals.Read, and Globals.Write
        for eff in ["Globals", "Globals.Read", "Globals.Write"] {
            let body = eff == "Globals.Read" ? "return g" : (eff == "Globals.Write" ? "g := 1\nreturn 1" : "g := g + 1\nreturn g")
            let src = """
            var g: Int := 0
            @sideEffects(\(eff))
            fn worker() -> Int {
                \(body)
            }
            fn main() {
                let _ := std.threads.launch(invocation worker())
            }
            """
            await assertCompileError(src) { err in
                guard case .typeMismatch = err.kind else {
                    XCTFail("expected typeMismatch from std.threads.launch for \(eff), got \(err)")
                    return
                }
            }
        }

        // reflect.* hierarchy checks for Globals, Globals.Read, Globals.Write
        let reflectSource = """
        @sideEffects(Globals)
        fn fnBoth() {}

        @sideEffects(Globals.Read)
        fn fnRead() {}

        @sideEffects(Globals.Write)
        fn fnWrite() {}

        @sideEffects(Globals.Read, Globals.Write)
        fn fnPair() {}

        @sideEffects(Globals)
        object GlobalsObj {
            public fn a() {}
        }

        @sideEffects(Globals.Read)
        fn checkFromRead() -> Bool {
            comptime {
                if not reflect.callerPermitsSideEffect(ReflectSideEffect.GlobalsRead) {
                    compileError("expected caller to permit Globals.Read")
                }
                if reflect.callerPermitsSideEffect(ReflectSideEffect.GlobalsWrite) {
                    compileError("expected caller NOT to permit Globals.Write")
                }
                if reflect.callerPermitsSideEffect(ReflectSideEffect.Globals) {
                    compileError("expected caller NOT to permit Globals")
                }
                if not reflect.hasSideEffect(fnBoth, ReflectSideEffect.GlobalsRead) or not reflect.hasSideEffect(fnBoth, ReflectSideEffect.GlobalsWrite) {
                    compileError("expected Globals to permit Globals.Read and Globals.Write")
                }
                if not reflect.hasSideEffect(fnPair, ReflectSideEffect.Globals) {
                    compileError("expected Globals.Read+Globals.Write to permit Globals")
                }
                if reflect.hasSideEffect(fnRead, ReflectSideEffect.GlobalsWrite) or reflect.hasSideEffect(fnRead, ReflectSideEffect.Globals) {
                    compileError("expected Globals.Read NOT to permit Globals.Write or Globals")
                }
                if reflect.hasSideEffect(fnWrite, ReflectSideEffect.GlobalsRead) or reflect.hasSideEffect(fnWrite, ReflectSideEffect.Globals) {
                    compileError("expected Globals.Write NOT to permit Globals.Read or Globals")
                }
                if reflect.getFuncSideEffects(fnRead).get(0) != ReflectSideEffect.GlobalsRead {
                    compileError("expected GlobalsRead variant")
                }
                if reflect.getObjSideEffects(GlobalsObj).get(0) != ReflectSideEffect.Globals {
                    compileError("expected Globals obj variant")
                }
            }
            return true
        }

        fn main() {
            println(checkFromRead())
        }
        """
        try await assertEqualAsync(try await run(reflectSource), "true\n")
    }

    func testMutableGlobalBorrowLocksAndWithinCallExclusivity() async throws {
        // Active Read lock permits Globals.Read and rejects Globals.Write / Globals
        let readLockAllowsStateRead = """
        var gArr: Array<Int> := [10, 20, 30]

        @sideEffects(Globals.Read)
        fn readLen() -> Int = gArr.count()

        @sideEffects(Globals.Read)
        fn inspectView(xs: Array<Int>) -> Int = xs.count() + gArr.get(0)

        fn main() {
            {
                let win := gArr.slice(0, 2)
                println(win.count() + readLen())
            }
            println(inspectView(gArr))
        }
        """
        try await assertEqualAsync(try await run(readLockAllowsStateRead), "5\n13\n")

        // Active Read lock rejects Globals.Write and Globals
        for eff in ["Globals.Write", "Globals"] {
            let body = (eff == "Globals.Write") ? "gArr := [1]" : "gArr.clear()"
            let src = """
            var gArr: Array<Int> := [1, 2, 3]
            @sideEffects(\(eff))
            fn mutateG() { \(body) }
            fn main() {
                let win := gArr.slice(0, 2)
                mutateG()
                println(win.count())
            }
            """
            await assertCompileError(src) { err in
                guard case .pointerError(let msg) = err.kind else {
                    XCTFail("expected pointerError for Read lock + \(eff), got \(err)")
                    return
                }
                XCTAssertTrue(msg.contains("borrowed"))
            }
        }

        // Active Exclusive lock rejects Globals.Read, Globals.Write, and Globals
        for eff in ["Globals.Read", "Globals.Write", "Globals"] {
            let body = (eff == "Globals.Read") ? "return gArr.count()" : ((eff == "Globals.Write") ? "gArr := [1]\nreturn 1" : "gArr.clear()\nreturn 0")
            let src = """
            var gArr: Array<Int> := [1, 2, 3]
            @sideEffects(\(eff))
            fn touchG() -> Int { \(body) }
            fn main() {
                let win := gArr.mutSlice(0, 2)
                println(touchG())
                println(win.count())
            }
            """
            await assertCompileError(src) { err in
                guard case .pointerError(let msg) = err.kind else {
                    XCTFail("expected pointerError for Exclusive lock + \(eff), got \(err)")
                    return
                }
                XCTAssertTrue(msg.contains("exclusively borrowed"))
            }
        }

        // Within-call exclusivity: passing mut gArr to a Globals.Read callee is rejected
        let mutArgWithStateReadRejected = """
        var gArr: Array<Int> := [1, 2, 3]
        @sideEffects(Globals.Read)
        fn mutAndRead(a: mut Array<Int>) -> Int {
            a.add(4)
            return gArr.count()
        }
        fn main() {
            println(mutAndRead(mut gArr))
        }
        """
        await assertCompileError(mutArgWithStateReadRejected) { err in
            guard case .pointerError = err.kind else {
                XCTFail("expected pointerError, got \(err)")
                return
            }
        }
    }

    // MARK: - Part 2: Pure-Read Conditions & Pure-Read Short-Circuit RHS

    func testPureReadConditionsAcceptedCases() async throws {
        let source = """
        var gLimit: Int := 10
        var gHits: Int := 12

        @sideEffects(Globals.Read)
        fn isThresholdReached() -> Bool = gHits > gLimit

        @sideEffects(IO.Console, Blocking)
        fn logCheck(tag: String) -> Bool {
            println(tag)
            return true
        }

        @sideEffects(Time)
        fn checkTime() -> Bool = true

        @sideEffects(Contained)
        synchronized object Counter {
            public let limit: Int
            isolated var v: Int := 0
            public fn init(v: Int, limit: Int) {
                self.v := v
                self.limit := limit
            }
            public mutating fn increment() -> Int {
                self.v := self.v + 1
                return self.v
            }
            public fn get() -> Int = self.v
            public fn isAtLimit() -> Bool = self.v >= self.limit
            public fn checkSelfInCond() -> Bool {
                if self.isAtLimit() {
                    return true
                }
                return false
            }
        }

        object Box {
            public var v: Int
            public fn init(v: Int) { self.v := v }
            public fn isPositive() -> Bool = self.v > 0
            public mutating fn popCheck() -> Bool {
                if self.v > 0 {
                    self.v := self.v - 1
                    return true
                }
                return false
            }
        }

        fn takeAndCheck(take p: single mut ptr Box) -> Bool = p.v > 0
        fn tryPopBox(b: mut Box) -> Bool = b.popCheck()
        fn readView(b: view Box) -> Bool = b.isPositive()

        fn main() {
            let nums := [10, 20, 30, 40]
            let i := 1
            if i < nums.count() and nums[i] == 20 {
                println("bounds-ok")
            }

            if nums[0..<3].count() == 3 and readView(Box(v: 5)) {
                println("slice-view-ok")
            }

            if isThresholdReached() and checkTime() and logCheck("io-in-cond") {
                println("effects-ok")
            } else if isThresholdReached() {
                println("unreachable")
            }

            let optNum := Some(5)
            match optNum {
                Some(n) if n > 0 and isThresholdReached() => { println("guard-ok") }
                _ => {}
            }

            let c := Counter(v: 7, limit: 10)
            let r: sync const ptr Counter := c
            let counters := [c]
            let constCounters: Array<sync const ptr Counter> := [r]
            let optC: Optional<sync mut ptr Counter> := Some(c)
            let optConstC: Optional<sync const ptr Counter> := Some(r)
            let resC: Result<sync mut ptr Counter, String> := Ok(c)
            let snap := counters[0].get()
            let rSnap := r.get()
            if counters.count() > 0 and snap == 7 and rSnap == 7 and c.limit == 10 and r.limit == 10 and constCounters[0].limit == 10 and optC.isSome() and optConstC.isSome() and resC.isOk() and not optC.isNone() and not resC.isErr() {
                println("sync-read-ok")
            }
            let ready := true
            let atLimit := c.checkSelfInCond()
            if ready and counters[0].limit > 5 and not atLimit {
                println("sync-let-ok")
            }
            // Unconditional LHS of `and` / `or` outside conditions
            let lhsOk := r.get() > 0 and ready
            println(lhsOk)
            // Top-level while on sync const ptr without restricted RHS
            var once := Counter(v: 1, limit: 5)
            while once.get() > 0 {
                let _ := once.increment()
                break
            }

            // Unconditional LHS of `and` / `or` outside conditions
            var owned: single mut ptr Box := Box(v: 9)
            let movedAndFlag := takeAndCheck(take owned) and isThresholdReached() and true
            println(movedAndFlag)

            var stack := Box(v: 2)
            let poppedAndOk := tryPopBox(mut stack) and stack.isPositive()
            println(poppedAndOk)

            // Non-short-circuiting `xor` outside conditions
            var a := Box(v: 1)
            var b := Box(v: 0)
            let one := tryPopBox(mut a) xor tryPopBox(mut b)
            println(one)

            // Top-level while condition (without restricted RHS)
            var countdown := Box(v: 2)
            while tryPopBox(mut countdown) {
                println("tick")
            }

            // Closure literal inside `if` mutating its own local var
            if std.collections.any(nums, fn (x: Int) -> Bool {
                var t := x
                t := t + 1
                return t > 35
            }) {
                println("closure-var-ok")
            }
        }
        """
        let expected = """
        bounds-ok
        slice-view-ok
        io-in-cond
        effects-ok
        guard-ok
        sync-read-ok
        sync-let-ok
        true
        true
        true
        true
        tick
        tick
        closure-var-ok

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    func testPureReadConditionRejectsTakeAndMut() async throws {
        let preamble = """
        object Res {
            public var v: Int
            public fn init(v: Int) { self.v := v }
            public mutating fn bump() -> Bool {
                self.v := self.v + 1
                return true
            }
        }
        fn send(take r: single mut ptr Res) -> Bool = r.v > 0
        fn tryMut(r: mut Res) -> Bool = r.bump()
        """

        // take in if, else if, match guard, and RHS of and/or in let, var, return, while
        let takeCases: [(String, String)] = [
            ("if send(take res) {}", "an 'if' condition"),
            ("if false {} else if send(take res) {}", "an 'else if' condition"),
            ("match Some(1) { Some(_) if send(take res) => {}\n_ => {} }", "a 'match' guard"),
            ("let ok := ready and send(take res)", "short-circuiting 'and'"),
            ("var ok := false or send(take res)", "short-circuiting 'or'"),
            ("fn helper(ready: Bool, take r: single mut ptr Res) -> Bool { return ready and send(take r) }", "short-circuiting 'and'"),
            ("while ready and send(take res) {}", "short-circuiting 'and'"),
        ]
        for (stmt, ctxDesc) in takeCases {
            let src = if stmt.hasPrefix("fn helper") {
                """
                \(preamble)
                \(stmt)
                fn main() {}
                """
            } else {
                """
                \(preamble)
                fn main() {
                    let ready := true
                    var res: single mut ptr Res := Res(v: 1)
                    \(stmt)
                }
                """
            }
            await assertPureReadViolation(src, contains: ["'take'", ctxDesc])
        }

        // Destructive take slot in if, else if, RHS of or
        let slotCases: [(String, String)] = [
            ("if takeOpt(take h.slot) {}", "an 'if' condition"),
            ("if false {} else if takeOpt(take h.slot) {}", "an 'else if' condition"),
            ("let ok := false or takeOpt(take h.slot)", "short-circuiting 'or'"),
        ]
        for (stmt, ctxDesc) in slotCases {
            let src = """
            \(preamble)
            object Holder {
                public var slot: Optional<single mut ptr Res>
                public fn init() { self.slot := Some(Res(v: 1)) }
            }
            fn takeOpt(take opt: Optional<single mut ptr Res>) -> Bool = opt.isSome()
            fn main() {
                var h := Holder()
                \(stmt)
            }
            """
            await assertPureReadViolation(src, contains: ["'take'", ctxDesc])
        }

        // No cascading false "use of moved variable" error when take is rejected on RHS
        let noCascadingMovedError = """
        \(preamble)
        fn main() {
            let ready := true
            var res: single mut ptr Res := Res(v: 1)
            let ok := ready and send(take res)
            println(res.v)
            println(ok)
        }
        """
        await assertPureReadViolation(noCascadingMovedError, contains: ["'take'", "short-circuiting 'and'"])

        // mut argument in if, else if, match guard, RHS of and/or
        let mutCases: [(String, String)] = [
            ("if tryMut(mut r) {}", "an 'if' condition"),
            ("if false {} else if tryMut(mut r) {}", "an 'else if' condition"),
            ("match Some(1) { Some(_) if tryMut(mut r) => {}\n_ => {} }", "a 'match' guard"),
            ("let ok := ready and tryMut(mut r)", "short-circuiting 'and'"),
            ("let ok := ready or tryMut(mut r)", "short-circuiting 'or'"),
            ("while ready and tryMut(mut r) {}", "short-circuiting 'and'"),
        ]
        for (stmt, ctxDesc) in mutCases {
            let src = """
            \(preamble)
            fn main() {
                let ready := true
                var r := Res(v: 1)
                \(stmt)
            }
            """
            await assertPureReadViolation(src, contains: ["'mut'", ctxDesc])
        }
    }

    func testPureReadConditionRejectsMutatingMethodsAndGenericTypespecBounds() async throws {
        // mutating fn on var, mut T param, single mut ptr, self, sync mut ptr (binding & rvalue)
        let varMutating = """
        object Stack {
            public var n: Int := 1
            public mutating fn popCheck() -> Bool { self.n := 0; return true }
        }
        fn main() {
            var s := Stack()
            if s.popCheck() { println("no") }
        }
        """
        await assertPureReadViolation(varMutating, contains: ["mutating method 'popCheck'", "an 'if' condition"])

        let mutParamMutating = """
        object Stack {
            public var n: Int := 1
            public mutating fn popCheck() -> Bool { self.n := 0; return true }
        }
        fn check(s: mut Stack) -> Bool = true and s.popCheck()
        fn main() {}
        """
        await assertPureReadViolation(mutParamMutating, contains: ["mutating method 'popCheck'", "short-circuiting 'and'"])

        let singleMutPtrMutating = """
        object Stack {
            public var n: Int := 1
            public mutating fn popCheck() -> Bool { self.n := 0; return true }
        }
        fn main() {
            let p: single mut ptr Stack := Stack()
            if false {
            } else if p.popCheck() {
                println("no")
            }
        }
        """
        await assertPureReadViolation(singleMutPtrMutating, contains: ["mutating method 'popCheck'", "an 'else if' condition"])

        let selfMutating = """
        object Stack {
            public var n: Int := 1
            public mutating fn step() -> Bool { self.n := 0; return true }
            public mutating fn test() {
                match Some(1) {
                    Some(_) if self.step() => {}
                    _ => {}
                }
            }
        }
        fn main() {}
        """
        await assertPureReadViolation(selfMutating, contains: ["mutating method 'step'", "a 'match' guard"])

        let syncBindingMutating = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public mutating fn increment() -> Int { self.v := self.v + 1; return self.v }
        }
        fn main() {
            let ready := true
            let c := Counter()
            if ready and c.increment() > 0 {}
        }
        """
        await assertPureReadViolation(syncBindingMutating, contains: ["mutating method 'increment'", "an 'if' condition"])

        let syncRvalueMutating = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public mutating fn increment() -> Int { self.v := self.v + 1; return self.v }
        }
        fn main() {
            let ready := true
            let counters := [Counter()]
            let ok := ready and counters[0].increment() > 0
            println(ok)
        }
        """
        await assertPureReadViolation(syncRvalueMutating, contains: ["mutating method 'increment'", "short-circuiting 'and'"])

        // Parametric generic typespec mutating fn rejected at declaration time WITHOUT instantiation
        let genericMutContiguousRejected = """
        fn badGeneric<C: MutContiguous<Int>>(c: mut C) -> Bool {
            if c.atMut(0) > 0 {
                return true
            }
            return false
        }
        fn main() {}
        """
        await assertPureReadViolation(genericMutContiguousRejected, contains: ["mutating method 'atMut'", "an 'if' condition"])

        let genericCustomTypespecRejected = """
        typespec Resettable = object {
            mutating fn reset() -> Bool
        }
        fn checkReset<R: Resettable>(r: mut R) -> Bool = true or r.reset()
        fn main() {}
        """
        await assertPureReadViolation(genericCustomTypespecRejected, contains: ["mutating method 'reset'", "short-circuiting 'or'"])
    }

    func testPureReadConditionRejectsStateWriteAndSyncMutPtrCapabilities() async throws {
        // Globals.Write and Globals calls rejected; Globals.Read allowed
        for eff in ["Globals.Write", "Globals"] {
            let body = (eff == "Globals.Write") ? "g := 1\nreturn true" : "g := g + 1\nreturn true"
            let src = """
            var g: Int := 0
            @sideEffects(\(eff))
            fn hit() -> Bool { \(body) }
            fn main() {
                let ready := true
                let ok := ready and hit()
                println(ok)
            }
            """
            await assertPureReadViolation(src, contains: ["hit", eff, "short-circuiting 'and'"])
        }

        // Passing sync mut ptr or container holding it as an argument inside condition rejected
        let syncArgCases = [
            """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            fn bumpAndCheck(c: sync mut ptr Counter) -> Bool = true
            fn main() {
                let c := Counter()
                if true and bumpAndCheck(c) {}
            }
            """,
            """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            fn inspectCounters(cs: Array<sync mut ptr Counter>) -> Bool = cs.count() > 0
            fn main() {
                let cs := [Counter()]
                if inspectCounters(cs) {}
            }
            """,
            """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            fn inspectOpt(o: Optional<sync mut ptr Counter>) -> Bool = o.isSome()
            fn main() {
                let o: Optional<sync mut ptr Counter> := Some(Counter())
                let ok := true or inspectOpt(o)
                println(ok)
            }
            """,
        ]
        for src in syncArgCases {
            await assertPureReadViolation(src, contains: ["sync mut ptr Counter"])
        }

        // Higher-order callback methods on containers holding sync mut ptr rejected inside condition
        let optFilterRejected = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public mutating fn increment() -> Int { self.v := self.v + 1; return self.v }
        }
        fn main() {
            let optC: Optional<sync mut ptr Counter> := Some(Counter())
            if optC.filter(fn (c: sync mut ptr Counter) -> Bool = c.increment() > 0).isSome() {}
        }
        """
        await assertPureReadViolation(optFilterRejected, contains: ["filter", "sync mut ptr", "an 'if' condition"])

        let optUnwrapOrElseRejected = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn get() -> Int = self.v
        }
        fn main() {
            let optC: Optional<sync mut ptr Counter> := Some(Counter())
            if optC.unwrapOrElse(fn () -> sync mut ptr Counter = Counter()).get() >= 0 {}
        }
        """
        await assertPureReadViolation(optUnwrapOrElseRejected, contains: ["unwrapOrElse", "sync mut ptr", "an 'if' condition"])
    }

    func testPureReadConditionPrecedenceInvocationsClosuresComptimeAndDeepChain() async throws {
        // Precedence & chaining
        let precedenceCases: [(String, String)] = [
            ("let ok := a and (b or tryMut(mut x))", "short-circuiting 'and'"),
            ("let ok := (a and tryMut(mut x)) and c", "short-circuiting 'and'"),
            ("let ok := a or b and tryMut(mut x)", "short-circuiting 'or'"),
            ("let ok := a or tryMut(mut x) and c", "short-circuiting 'or'"),
        ]
        for (stmt, ctxDesc) in precedenceCases {
            let src = """
            object X {
                public var v: Int := 0
                public mutating fn bump() -> Bool { self.v := 1; return true }
            }
            fn tryMut(x: mut X) -> Bool = x.bump()
            fn main() {
                let a := true
                let b := false
                let c := true
                var x := X()
                \(stmt)
                println(ok)
            }
            """
            await assertPureReadViolation(src, contains: ["'mut'", ctxDesc])
        }

        // take / mut inside invocation inside restricted context
        let invocationTakeRejected = """
        object Job { public let id: Int }
        fn worker(take j: single mut ptr Job) -> Int = j.id
        fn accept(take inv: single const ptr Invocation<Int>) -> Bool = execute(take inv) > 0
        fn main() {
            var j: single mut ptr Job := Job(id: 1)
            let ok := true and accept(invocation worker(take j))
            println(ok)
        }
        """
        await assertPureReadViolation(invocationTakeRejected, contains: ["'take'", "short-circuiting 'and'"])

        let invocationMutRejected = """
        object Job { public var id: Int }
        fn worker(j: mut Job) -> Int { j.id := 2; return j.id }
        fn accept(take inv: single const ptr Invocation<Int>) -> Bool = execute(take inv) > 0
        fn main() {
            var j := Job(id: 1)
            if accept(invocation worker(mut j)) {}
        }
        """
        await assertPureReadViolation(invocationMutRejected, contains: ["'mut'", "an 'if' condition"])

        // Closure [take item] capture inside restricted context
        let closureMoveCaptureRejected = """
        object Item { public let id: Int }
        fn runCheck(f: view @sideEffects(Pure) () -> Bool) -> Bool = f()
        fn main() {
            var item: single mut ptr Item := Item(id: 1)
            let ok := true and runCheck(fn [take item] () -> Bool = item.id > 0)
            println(ok)
        }
        """
        await assertPureReadViolation(closureMoveCaptureRejected, contains: ["'take'", "short-circuiting 'and'"])

        // comptime (flag and mutHelper(mut x)) inside if and in let
        let comptimeMutCases = [
            """
            struct S { v: Int }
            comptime fn mutHelper(s: mut S) -> Bool { s.v := 1; return true }
            fn main() {
                var x := S(v: 0)
                let flag := true
                if comptime (flag and mutHelper(mut x)) {}
            }
            """,
            """
            struct S { v: Int }
            comptime fn mutHelper(s: mut S) -> Bool { s.v := 1; return true }
            fn main() {
                var x := S(v: 0)
                let flag := true
                let b := comptime (flag and mutHelper(mut x))
                println(b)
            }
            """,
        ]
        for src in comptimeMutCases {
            await assertPureReadViolation(src, contains: ["'mut'"])
        }

        // Deeply nested and/or chain stress test in -Onone debug mode
        let terms = (0..<64).map { i in "((x + \(i)) >= \(i))" }
        let chain = terms.joined(separator: " and ")
        let stressSource = """
        fn main() {
            let x := 10
            if \(chain) {
                println("deep-ok")
            }
        }
        """
        try await assertEqualAsync(try await run(stressSource), "deep-ok\n")
    }

    func testShortCircuitRHSDroppableTemporary() async throws {
        let source = """
        @sideEffects(IO.Console, Blocking)
        object DroppableProbe {
            public let tag: String
            public fn init(tag: String) { self.tag := tag }
            public fn isOk() -> Bool {
                println("ok:" ++ self.tag)
                return true
            }
            @sideEffects(IO.Console, Blocking)
            deinit {
                println("drop:" ++ self.tag)
            }
        }

        @sideEffects(IO.Console, Blocking)
        fn makeDroppable(tag: String) -> DroppableProbe = DroppableProbe(tag: tag)

        fn main() {
            let a := false and makeDroppable("a").isOk()
            let b := true and makeDroppable("b").isOk()
            let c := true or makeDroppable("c").isOk()
            let d := false or makeDroppable("d").isOk()
            println(a)
            println(b)
            println(c)
            println(d)
        }
        """
        let expected = """
        ok:b
        drop:b
        ok:d
        drop:d
        false
        true
        true
        true

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    func testExplicitElseIfBlockVsChainedElseIfDiagnostics() async throws {
        let explicitElseBlock = """
        struct Res { id: Int }
        fn send(take r: single mut ptr Res) -> Bool = r.id > 0
        fn main() {
            var res: single mut ptr Res := Res(id: 1)
            if false {} else {
                if send(take res) {}
            }
        }
        """
        await assertCompileError(explicitElseBlock) { err in
            guard case .pureReadConditionViolation(let msg) = err.kind else {
                XCTFail("expected pureReadConditionViolation, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("an 'if' condition"), "got: \(msg)")
            XCTAssertFalse(msg.contains("an 'else if' condition"), "got: \(msg)")
        }

        let chainedElseIf = """
        struct Res { id: Int }
        fn send(take r: single mut ptr Res) -> Bool = r.id > 0
        fn main() {
            var res: single mut ptr Res := Res(id: 1)
            if false {} else if send(take res) {}
        }
        """
        await assertPureReadViolation(chainedElseIf, contains: ["'take'", "an 'else if' condition"])
    }

    func testStatefulSinglePtrClosureGlobalVsStateReadRejected() async throws {
        let source = """
        struct Counter { v: Int }
        fn makeCounter() -> single const ptr @sideEffects(Contained) () -> Int {
            let c: single mut ptr Counter := Counter(v: 0)
            return @sideEffects(Contained) fn [take c] () -> Int {
                c.v := c.v + 1
                return c.v
            }
        }
        var gCb: single const ptr @sideEffects(Contained) () -> Int := makeCounter()

        @sideEffects(Globals.Read)
        fn callAndRead(cb: view @sideEffects(Contained) () -> Int) -> Int {
            let x := cb()
            let _ := gCb()
            return x
        }

        fn main() {
            println(callAndRead(gCb))
        }
        """
        await assertCompileError(source) { err in
            guard case .pointerError(let msg) = err.kind else {
                XCTFail("expected pointerError, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("gCb"), "got: \(msg)")
        }
    }

    func testSnapshotFirstSyncCallsAndConstPtrInPureReadConditions() async throws {
        let preamble = """
        @sideEffects(Contained)
        synchronized object Counter {
            public let limit: Int
            isolated var v: Int := 0
            public fn init(v: Int, limit: Int) {
                self.v := v
                self.limit := limit
            }
            public fn get() -> Int = self.v
        }
        fn inspectConst(c: sync const ptr Counter) -> Bool = c.get() > 0
        fn inspectConstArr(a: Array<sync const ptr Counter>) -> Bool = a.count() > 0
        fn inspectConstOpt(o: Optional<sync const ptr Counter>) -> Bool = o.isSome()
        fn runCheck(f: view @sideEffects(Pure) () -> Bool) -> Bool = f()
        """

        // Direct non-mutating call on sync mut ptr and sync const ptr rejected in all 5 contexts + while
        let callCases: [(String, String, String)] = [
            ("if c.get() > 0 {}", "sync mut ptr Counter", "an 'if' condition"),
            ("if counters[0].get() > 0 {}", "sync mut ptr Counter", "an 'if' condition"),
            ("if r.get() > 0 {}", "sync const ptr Counter", "an 'if' condition"),
            ("if constCounters[0].get() > 0 {}", "sync const ptr Counter", "an 'if' condition"),
            ("if false {} else if r.get() > 0 {}", "sync const ptr Counter", "an 'else if' condition"),
            ("match Some(1) { Some(_) if r.get() > 0 => {}\n_ => {} }", "sync const ptr Counter", "a 'match' guard"),
            ("let ok := ready and r.get() > 0", "sync const ptr Counter", "the right-hand side of short-circuiting 'and'"),
            ("let ok := false or r.get() > 0", "sync const ptr Counter", "the right-hand side of short-circuiting 'or'"),
            ("while ready and r.get() > 0 {}", "sync const ptr Counter", "the right-hand side of short-circuiting 'and'"),
        ]
        for (stmt, ptrDesc, ctxDesc) in callCases {
            let src = """
            \(preamble)
            fn main() {
                let ready := true
                let c := Counter(v: 1, limit: 10)
                let r: sync const ptr Counter := c
                let counters := [c]
                let constCounters: Array<sync const ptr Counter> := [r]
                \(stmt)
            }
            """
            await assertPureReadViolation(src, contains: ["Cannot call method 'get' on '\(ptrDesc)' inside \(ctxDesc)"])
        }

        // Passing sync const ptr or containers holding it as call argument or closure capture initializer
        let argCases: [(String, String)] = [
            ("if inspectConst(r) {}", "sync const ptr Counter"),
            ("if inspectConstArr(constCounters) {}", "std.collections.Array<sync const ptr Counter>"),
            ("let ok := ready and inspectConstOpt(optConst)", "Optional<sync const ptr Counter>"),
            ("if runCheck(fn [r] () -> Bool = true) {}", "sync const ptr Counter"),
            ("let ok := false or runCheck(fn [rCopy := r] () -> Bool = true)", "sync const ptr Counter"),
        ]
        for (stmt, expectedDesc) in argCases {
            let src = """
            \(preamble)
            fn main() {
                let ready := true
                let r: sync const ptr Counter := Counter(v: 1, limit: 10)
                let constCounters: Array<sync const ptr Counter> := [r]
                let optConst: Optional<sync const ptr Counter> := Some(r)
                \(stmt)
            }
            """
            await assertPureReadViolation(src, contains: ["Cannot pass '\(expectedDesc)'"])
        }

        // Higher-order callback method on Optional<sync const ptr Counter>
        let optConstFilter = """
        \(preamble)
        fn main() {
            let optConst: Optional<sync const ptr Counter> := Some(Counter(v: 1, limit: 10))
            if optConst.filter(fn (c: sync const ptr Counter) -> Bool = c.get() > 0).isSome() {}
        }
        """
        await assertPureReadViolation(optConstFilter, contains: ["filter", "sync const ptr Counter", "an 'if' condition"])

        let optConstUnwrapOrElse = """
        \(preamble)
        fn main() {
            let optConst: Optional<sync const ptr Counter> := Some(Counter(v: 1, limit: 10))
            if optConst.unwrapOrElse(fn () -> sync const ptr Counter = Counter(v: 2, limit: 10)).limit > 0 {}
        }
        """
        await assertPureReadViolation(optConstUnwrapOrElse, contains: ["unwrapOrElse", "sync const ptr Counter", "an 'if' condition"])
    }

    func testMatchGuardAllowsNewtypeBool() async throws {
        let source = """
        newtype Flag = Bool
        union Choice = | A(x: Int) | B

        fn main() {
            let c := Choice.A(x: 42)
            match c {
                A(n) if Flag(n > 10) => println(n)
                _ => println(0)
            }
        }
        """
        try await assertEqualAsync(try await run(source), "42\n")
    }
}
