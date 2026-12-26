import XCTest
@testable import LilaCompiler

final class LilaBlockingAndDebugPrintTests: LilaTestCase {
    private func runIO(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (stdout: String, stderr: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureIOWithWarnings(
            source: source,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    private func assertCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(
            try await runIO(source, strictness: strictness, buildMode: buildMode),
            file: file,
            line: line
        ) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    private func assertParseError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaParseError) -> Void
    ) async {
        await assertThrowsAsync(
            try await runIO(source),
            file: file,
            line: line
        ) { error in
            guard let parseError = error as? LilaParseError else {
                XCTFail("expected LilaParseError, got \(error)", file: file, line: line)
                return
            }
            XCTAssertNotNil(parseError.span, file: file, line: line)
            check(parseError)
        }
    }

    // MARK: - 1. Blocking Effect Acceptance & Reflection

    func testBlockingAcceptAndReflection() async throws {
        let accepted = """
        @sideEffects(Pure)
        fn compute() -> Int {
            return 21
        }

        fn defaultCaller() -> Int {
            println("unannotated-ok")
            let h := std.threads.launch(invocation compute())
            return std.threads.join(take h)
        }

        @sideEffects(IO.Console, Blocking)
        fn explicitPrint(msg: String) {
            print(msg)
            println("!")
        }

        @sideEffects(Threads, Blocking)
        fn explicitJoin(take h: single const ptr LiThreadHandle<Int>) -> Int {
            return std.threads.join(take h)
        }

        @sideEffects(Time, Blocking)
        fn explicitSleep() {
            std.time.sleep(std.time.durationFromMilliseconds(1))
        }

        @sideEffects(IO, Environment, Time, Random, Blocking)
        fn allOutsideAndBlocking() -> Int {
            return 7
        }

        @sideEffects(Outside)
        fn outsideReflectionCheck() -> Bool {
            comptime {
                let allEff := reflect.sideEffects(allOutsideAndBlocking)
                if allEff.count() != 2 or allEff[0] != ReflectSideEffect.Outside or allEff[1] != ReflectSideEffect.Blocking {
                    compileError("four Outside siblings plus Blocking must normalize to [Outside, Blocking]")
                }
                let joinEff := reflect.sideEffects(explicitJoin)
                if joinEff.count() != 2 or joinEff[0] != ReflectSideEffect.Threads or joinEff[1] != ReflectSideEffect.Blocking {
                    compileError("explicitJoin should report [Threads, Blocking]")
                }
                if not reflect.hasSideEffect(allOutsideAndBlocking, ReflectSideEffect.Blocking) {
                    compileError("allOutsideAndBlocking must satisfy Blocking")
                }
                if not reflect.hasSideEffect(explicitJoin, ReflectSideEffect.Blocking) {
                    compileError("Threads, Blocking must satisfy Blocking")
                }
                if reflect.callerPermitsSideEffect(ReflectSideEffect.Blocking) {
                    compileError("Outside caller must NOT permit Blocking")
                }
            }
            return true
        }

        @sideEffects(IO)
        fn nonBlockingIOReflectionCheck() -> Bool {
            comptime {
                if reflect.callerPermitsSideEffect(ReflectSideEffect.Blocking) {
                    compileError("IO without Blocking must not permit Blocking")
                }
                if reflect.hasSideEffect(nonBlockingIOReflectionCheck, ReflectSideEffect.Blocking) {
                    compileError("IO function must not have Blocking")
                }
            }
            return true
        }

        @sideEffects(Time)
        synchronized object ClockMonitor {
            isolated var ticks: Int := 0
            public mutating fn record() -> Int64 {
                self.ticks := self.ticks + 1
                return std.time.unixTimestampMs()
            }
        }

        @forbidSideEffects(Globals, Blocking, Threads, Sync)
        synchronized object NonBlockingMonitor {
            isolated var value: Int := 0
            public mutating fn bump() -> Int {
                self.value := self.value + 1
                return self.value
            }
        }

        fn main() {
            println(defaultCaller())
            explicitPrint("hi")
            let h := std.threads.launch(invocation compute())
            println(explicitJoin(take h))
            explicitSleep()
            println(outsideReflectionCheck())
            println(nonBlockingIOReflectionCheck())
            let c := ClockMonitor()
            println(c.record() > 0)
            let nb := NonBlockingMonitor()
            println(nb.bump())
        }
        """
        let (stdout, stderr, warnings) = try await runIO(accepted, strictness: .moderate)
        XCTAssertEqual(stdout, "unannotated-ok\n21\nhi!\n21\ntrue\ntrue\ntrue\n1\n")
        XCTAssertEqual(stderr, "")
        XCTAssertFalse(
            warnings.contains { $0.description.contains("[redundantSideEffects]") },
            "five Outside siblings should not emit redundantSideEffects, got: \(warnings)"
        )

        // Five Outside siblings also produce no redundancy warning in laborious
        let fiveSiblingsLab = """
        @sideEffects(IO, Environment, Time, Random, Blocking)
        fn allFive() -> Int = 1
        fn main() { let _ := allFive() }
        """
        let labRes = try await runIO(fiveSiblingsLab, strictness: .laborious)
        XCTAssertFalse(
            labRes.warnings.contains { $0.description.contains("[redundantSideEffects]") },
            "five Outside siblings should not emit redundantSideEffects in laborious, got: \(labRes.warnings)"
        )
    }

    // MARK: - 2. Blocking Effect Parse & Compile Rejections

    func testBlockingParseAndEffectRejections() async throws {
        await assertParseError("""
        @sideEffects(Outside.Blocking)
        fn bad() {}
        fn main() {}
        """) { err in
            XCTAssertTrue(err.message.contains("Blocking") && err.message.contains("Outside."), "got: \(err.message)")
        }

        await assertParseError("""
        @sideEffects(none, Blocking)
        fn bad() {}
        fn main() {}
        """) { err in
            XCTAssertTrue(err.message.contains("none"), "got: \(err.message)")
        }

        await assertParseError("""
        @sideEffects(Pure, Blocking)
        fn bad() {}
        fn main() {}
        """) { err in
            XCTAssertTrue(err.message.contains("Pure"), "got: \(err.message)")
        }

        // IO.Console without Blocking cannot call readLine (non-blocking println is allowed)
        await assertCompileError("""
        @sideEffects(IO.Console)
        fn bad() { let _ := std.io.readLine() }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.Console, Blocking")
            XCTAssertEqual(allowed, "IO.Console")
        }

        await assertCompileError("""
        @sideEffects(IO.FileSystem)
        fn bad() { let _ := std.fs.exists("x") }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.FileSystem, Blocking")
            XCTAssertEqual(allowed, "IO.FileSystem")
        }

        // @sideEffects(Contained) cannot call std.threads.join
        await assertCompileError("""
        @sideEffects(Contained)
        fn bad(take h: single const ptr LiThreadHandle<Int>) -> Int {
            return std.threads.join(take h)
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Threads, Blocking")
            XCTAssertEqual(allowed, "Contained")
        }

        // @sideEffects(Time) cannot call std.time.sleep
        await assertCompileError("""
        @sideEffects(Time)
        fn bad() {
            std.time.sleep(std.time.durationFromMilliseconds(1))
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Time, Blocking")
            XCTAssertEqual(allowed, "Time")
        }
    }

    func testSynchronizedObjectBlockingAndLaunchRejections() async throws {
        // Header rejections: Blocking, IO.Console+Blocking, @forbidSideEffects(Globals), Threads, Sync
        for ann in [
            "@sideEffects(Blocking)",
            "@sideEffects(IO.Console, Blocking)",
            "@forbidSideEffects(Globals)",
            "@sideEffects(Threads)",
            "@sideEffects(Sync)",
        ] {
            let src = """
            \(ann)
            synchronized object BadSync {
                isolated var v: Int := 0
                public fn get() -> Int = self.v
            }
            fn main() {}
            """
            await assertCompileError(src) { err in
                guard case .synchronizedObjectError(let msg) = err.kind else {
                    XCTFail("expected synchronizedObjectError for \(ann), got \(err)")
                    return
                }
                XCTAssertTrue(
                    msg.contains("Blocking") || msg.contains("Threads") || msg.contains("Sync"),
                    "expected forbidden effect in message for \(ann), got: \(msg)"
                )
            }
        }

        // Method-level Blocking rejection
        await assertCompileError("""
        synchronized object BadMethod {
            isolated var v: Int := 0
            @sideEffects(Blocking)
            public fn waitHere() {}
        }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError(let msg) = err.kind else {
                XCTFail("expected synchronizedObjectError, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("Blocking"), "got: \(msg)")
        }

        // Direct and transitive std.threads.join inside synchronized object caught by Blocking effect checking
        await assertCompileError("""
        synchronized object JoinDirect {
            isolated var v: Int := 0
            public fn wait(take h: single const ptr LiThreadHandle<Int>) -> Int {
                return std.threads.join(take h)
            }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Threads, Blocking")
            XCTAssertEqual(allowed, "Contained")
        }

        await assertCompileError("""
        @sideEffects(Blocking)
        fn waitHelper(take h: single const ptr LiThreadHandle<Int>) -> Int {
            return std.threads.join(take h)
        }
        synchronized object JoinTransitive {
            isolated var v: Int := 0
            public fn wait(take h: single const ptr LiThreadHandle<Int>) -> Int {
                return waitHelper(take h)
            }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Threads, Blocking")
            XCTAssertEqual(allowed, "Blocking")
        }

        // Direct and transitive blocking readLine inside synchronized object caught by effect checking
        await assertCompileError("""
        @sideEffects(IO.Console, Blocking)
        fn readHelper() { let _ := std.io.readLine() }
        synchronized object ReadTransitive {
            isolated var v: Int := 0
            public fn read() { readHelper() }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.Console, Blocking")
            XCTAssertEqual(allowed, "Contained")
        }

        // Direct and transitive std.threads.launch enforced by Threads side effect
        await assertCompileError("""
        @sideEffects(Pure) fn work() -> Int = 1
        synchronized object LaunchDirect {
            isolated var v: Int := 0
            public fn go() {
                let _ := std.threads.launch(invocation work())
            }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Threads")
            XCTAssertEqual(allowed, "Contained")
        }

        await assertCompileError("""
        @sideEffects(Pure) fn work() -> Int = 1
        @sideEffects(Threads)
        fn launchHelper() {
            let _ := std.threads.launch(invocation work())
        }
        synchronized object LaunchTransitive {
            isolated var v: Int := 0
            public fn go() {
                launchHelper()
            }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Threads")
            XCTAssertEqual(allowed, "Contained")
        }
    }

    // MARK: - 3. Strictness Diagnostics for Blocking

    func testBlockingStrictnessAndRedundancyDiagnostics() async throws {
        let redundantSrc = """
        @sideEffects(Concurrency, Threads)
        fn sub() {}

        @sideEffects(Blocking, Blocking)
        fn dup() {}

        fn main() {
            sub()
            dup()
        }
        """
        let easy = try await runIO(redundantSrc, strictness: .easy)
        XCTAssertTrue(easy.warnings.isEmpty, "easy should be silent, got: \(easy.warnings)")

        for level in [LilaStrictnessLevel.moderate, .laborious] {
            let res = try await runIO(redundantSrc, strictness: level)
            let msgs = res.warnings.map(\.description)
            XCTAssertTrue(
                msgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("'Threads'") && $0.contains("'Concurrency'") },
                "missing subsumed warning in \(level): \(msgs)"
            )
            XCTAssertTrue(
                msgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("duplicate side effect 'Blocking'") },
                "missing duplicate warning in \(level): \(msgs)"
            )
        }

        let suggestSrc = """
        fn callsPrintln() {
            let x := 1
            println(x)
        }

        fn callsJoin(take h: single const ptr LiThreadHandle<Int>) -> Int {
            let res := std.threads.join(take h)
            return res
        }

        @sideEffects(Pure) fn work() -> Int = 1

        fn main() {
            callsPrintln()
            let h := std.threads.launch(invocation work())
            println(callsJoin(take h))
        }
        """
        let mod = try await runIO(suggestSrc, strictness: .moderate)
        let modMsgs = mod.warnings.map(\.description)
        XCTAssertTrue(
            modMsgs.contains { $0.contains("[missingSideEffects]") && $0.contains("'callsPrintln'") && $0.contains("IO.Console") },
            "expected IO.Console suggestion, got: \(modMsgs)"
        )
        XCTAssertTrue(
            modMsgs.contains { $0.contains("[missingSideEffects]") && $0.contains("'callsJoin'") && $0.contains("Threads, Blocking") },
            "expected Threads, Blocking suggestion, got: \(modMsgs)"
        )
    }

    // MARK: - 4. Debug.println Debug, Comptime & Release Semantics

    func testDebugPrintlnAllowedContextsAndStderr() async throws {
        let src = """
        open std.convert { intToString }

        @sideEffects(Pure)
        fn pureWithDebug(x: Int) -> Int {
            Debug.println("pure-fn:" ++ intToString(x))
            let clos := @sideEffects(Pure) fn (y: Int) -> Int {
                Debug.println("pure-clos:" ++ intToString(y))
                return y + 1
            }
            return clos(x)
        }

        @sideEffects(Contained)
        fn noneWithDebug(x: Int) -> Int {
            Debug.println("none-fn")
            return x * 2
        }

        @sideEffects(Time)
        fn timeWithDebug() -> Int64 {
            Debug.println("time-fn")
            return std.time.unixTimestampMs()
        }

        synchronized object Mon {
            isolated var v: Int := 0
            public mutating fn bump() -> Int {
                self.v := self.v + 1
                Debug.println("sync:" ++ intToString(self.v))
                return self.v
            }
        }

        @sideEffects(Pure)
        fn checkCond(tag: String, ok: Bool) -> Bool {
            Debug.println(tag)
            return ok
        }

        comptime fn ctHelper(n: Int) -> Int {
            Debug.println("comptime-fn:" ++ intToString(n))
            return n + 10
        }

        comptime {
            Debug.println("comptime-block")
            let _ := ctHelper(5)
        }

        fn main() {
            println(pureWithDebug(3))
            println(noneWithDebug(4))
            println(timeWithDebug() > 0)
            let m := Mon()
            println(m.bump())

            if checkCond("if-cond", false) {
                println("bad")
            } else if checkCond("elseif-cond", true) {
                println("branch-ok")
            }

            let opt: Optional<Int> := Some(7)
            match opt {
                Some(v) if checkCond("match-guard", v == 7) => { println("match-ok") }
                _ => { println("bad") }
            }

            let andOk := true and checkCond("and-rhs", true)
            let orOk := false or checkCond("or-rhs", true)
            println(andOk and orOk)
        }
        """
        let (stdout, stderr, warnings) = try await runIO(src, strictness: .easy, buildMode: .debug)
        XCTAssertEqual(stdout, "4\n8\ntrue\n1\nbranch-ok\nmatch-ok\ntrue\n")
        XCTAssertTrue(warnings.isEmpty, "unexpected debug warnings: \(warnings)")
        XCTAssertEqual(
            stderr,
            """
            comptime-block
            comptime-fn:5
            pure-fn:3
            pure-clos:3
            none-fn
            time-fn
            sync:1
            if-cond
            elseif-cond
            match-guard
            and-rhs
            or-rhs

            """
        )
    }

    func testDebugPrintlnArgumentCheckingAndPrintableBans() async throws {
        // Calling a global-mutating function inside Debug.println(...) within @sideEffects(Pure) is rejected
        await assertCompileError("""
        var g: Int := 0
        @sideEffects(Globals)
        fn readAndBump() -> Int {
            g := g + 1
            return g
        }
        @sideEffects(Pure)
        fn bad() {
            Debug.println(readAndBump())
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // Same check still runs in release mode so release never hides errors
        await assertCompileError("""
        var g: Int := 0
        @sideEffects(Globals)
        fn readAndBump() -> Int {
            g := g + 1
            return g
        }
        @sideEffects(Pure)
        fn bad() {
            Debug.println(readAndBump())
        }
        fn main() {}
        """, buildMode: .release) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation in release mode, got \(err)")
                return
            }
        }

        // Undefined Debug member rejected
        await assertCompileError("""
        fn main() { Debug.print("hi") }
        """) { err in
            XCTAssertEqual(err, .undefinedMember(type: "Debug", member: "print"))
        }

        // Non-printable types rejected: Void, function, Invocation<R>, sync mut ptr T, link T
        await assertCompileError("""
        @sideEffects(Pure) fn nothing() {}
        fn main() { Debug.println(nothing()) }
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "non-Void value", actual: "Void"))
        }

        await assertCompileError("""
        fn foo() {}
        fn main() { Debug.println(foo) }
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "printable value", actual: "() -> Void"))
        }

        await assertCompileError("""
        @sideEffects(Pure) fn one() -> Int = 1
        fn main() {
            let inv := invocation one()
            Debug.println(inv)
        }
        """) { err in
            guard case .typeMismatch(expected: "printable value", _) = err.kind else {
                XCTFail("expected printable value error, got \(err)")
                return
            }
        }

        await assertCompileError("""
        synchronized object SyncVal {
            isolated var x: Int := 0
        }
        fn main() {
            let s := SyncVal()
            Debug.println(s)
        }
        """) { err in
            guard case .synchronizedObjectError = err.kind else {
                XCTFail("expected synchronizedObjectError, got \(err)")
                return
            }
        }

        await assertCompileError("""
        isolated object NodeHolder {
            var n: link Node
            public fn init() { self.n := Node(v: 1) }
            public fn bad() { Debug.println(self.n) }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """) { err in
            guard case .isolationError = err.kind else {
                XCTFail("expected isolationError for link T, got \(err)")
                return
            }
        }
    }

    func testDebugPrintlnStrictnessInvisibilityAndReleaseStripping() async throws {
        // In debug builds, Debug.println adds zero effects to inferred effect sets
        let broadLabSrc = """
        @sideEffects(Outside)
        fn pureWithDebug(x: Int) -> Int {
            Debug.println(x)
            return x + 1
        }

        fn main() {
            println(pureWithDebug(1))
        }
        """
        let debugLab = try await runIO(broadLabSrc, strictness: .laborious, buildMode: .debug)
        let debugMsgs = debugLab.warnings.map(\.description)
        XCTAssertTrue(
            debugMsgs.contains { $0.contains("[broadSideEffects]") && $0.contains("'pureWithDebug'") && $0.contains("replace with '@sideEffects(Pure)'") },
            "Debug.println must not pollute pureWithDebug effect inference, got: \(debugMsgs)"
        )

        let missingModSrc = """
        fn unannotatedWithDebug(x: Int) -> Int {
            let y := x + 1
            Debug.println(y)
            return y
        }

        fn main() {
            println(unannotatedWithDebug(2))
        }
        """
        let debugMod = try await runIO(missingModSrc, strictness: .moderate, buildMode: .debug)
        let debugModMsgs = debugMod.warnings.map(\.description)
        XCTAssertTrue(
            debugModMsgs.contains { $0.contains("[missingSideEffects]") && $0.contains("'unannotatedWithDebug'") && $0.contains("@sideEffects(Pure)") },
            "Debug.println must not pollute unannotatedWithDebug effect inference, got: \(debugModMsgs)"
        )

        // Release build emits [debugPrintInRelease] warning and strips both call and argument evaluation
        let releaseSrc = """
        var calls: Int := 0

        @sideEffects(Globals)
        fn sideEffectArg() -> String {
            calls := calls + 1
            return "SHOULD_NOT_RUN"
        }

        comptime {
            Debug.println("COMPTIME_STRIPPED")
        }

        fn main() {
            Debug.println(sideEffectArg())
            Debug.println("RUNTIME_STRIPPED")
            println(calls)
        }
        """
        let (stdout, stderr, warnings) = try await runIO(releaseSrc, strictness: .easy, buildMode: .release)
        XCTAssertEqual(stdout, "0\n")
        XCTAssertEqual(stderr, "")
        let releaseWarnings = warnings.filter { $0.description.contains("[debugPrintInRelease]") }
        XCTAssertEqual(releaseWarnings.count, 3, "expected 3 [debugPrintInRelease] warnings, got: \(warnings)")

        // IR dump in release mode contains no __debugPrintln and no Debug.println arg/call inside main
        let irRelease = try LilaRunner.dumpIR(source: releaseSrc, buildMode: .release)
        XCTAssertFalse(irRelease.contains("__debugPrintln"), "IR in release mode must not contain __debugPrintln")
        XCTAssertFalse(irRelease.contains("RUNTIME_STRIPPED"), "IR in release mode must strip Debug.println args")
        XCTAssertFalse(irRelease.contains("COMPTIME_STRIPPED"), "IR in release mode must strip comptime Debug.println args")
        if let mainStart = irRelease.range(of: "main() -> void {"),
           let mainEnd = irRelease.range(of: "\n}\n", range: mainStart.upperBound..<irRelease.endIndex) {
            let mainIR = String(irRelease[mainStart.lowerBound..<mainEnd.upperBound])
            XCTAssertFalse(mainIR.contains("sideEffectArg"), "main IR in release mode must not call sideEffectArg:\n\(mainIR)")
            XCTAssertFalse(mainIR.contains("debugNoOp"), "main IR in release mode must emit no debugNoOp instruction:\n\(mainIR)")
        } else {
            XCTFail("expected main() -> void { in IR dump:\n\(irRelease)")
        }
    }
}
