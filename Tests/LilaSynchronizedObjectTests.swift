import XCTest
@testable import LilaCompiler

final class LilaSynchronizedObjectTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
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

    private func assertParseError(
        _ source: String,
        message: String,
        expectedLine: Int,
        expectedColumn: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let parseError = error as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(error)", file: file, line: line)
            }
            XCTAssertEqual(parseError.message, message, file: file, line: line)
            XCTAssertEqual(parseError.line, expectedLine, file: file, line: line)
            XCTAssertEqual(parseError.column, expectedColumn, file: file, line: line)
            XCTAssertNotNil(parseError.span, file: file, line: line)
        }
    }

    private func assertPointerError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .pointerError(let msg) = typedErr.kind else {
                XCTFail("Expected pointerError, got \(error)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    msg.contains(substring),
                    "Expected '\(msg)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. Syntax, Placement & Parse Errors

    func testSyntaxScopesAndParseErrors() async throws {
        let validScopes = """
        module Mod {
            @sideEffects(Contained)
            public synchronized object ModCounter {
                isolated var v: Int := 0
                public mutating fn inc() { self.v := self.v + 1 }
                public fn get() -> Int = self.v
            }
        }

        fn helper() -> Int {
            @sideEffects(Contained)
            synchronized object LocalCounter {
                isolated var v: Int := 10
                public mutating fn inc() { self.v := self.v + 1 }
                public fn get() -> Int = self.v
            }
            let lc := LocalCounter()
            lc.inc()
            return lc.get() + makeWhereSync()
        }
        where {
            fn makeWhereSync() -> Int {
                let wc := WhereCounter()
                wc.inc()
                return wc.get()
            }
            @sideEffects(Contained)
            synchronized object WhereCounter {
                isolated var v: Int := 5
                public mutating fn inc() { self.v := self.v + 1 }
                public fn get() -> Int = self.v
            }
        }

        fn main() {
            let mc := Mod.ModCounter()
            mc.inc()
            println(mc.get())
            println(helper())
        }
        """
        try await assertEqualAsync(try await run(validScopes), "1\n17\n")

        let badSyntaxCases: [(source: String, message: String, line: Int, column: Int)] = [
            ("@sideEffects(Contained) synchronized struct S { x: Int } fn main() {}", "'synchronized' can only modify 'object'", 1, 38),
            ("@sideEffects(Contained) synchronized union U = | A fn main() {}", "'synchronized' can only modify 'object'", 1, 38),
            ("@sideEffects(Contained) synchronized fn f() {} fn main() {}", "'synchronized' can only modify 'object'", 1, 38),
            ("@sideEffects(Contained) synchronized public object BadOrder { isolated var x: Int := 0 } fn main() {}", "'public' must appear before 'synchronized' (e.g. 'public synchronized object ...')", 1, 38),
            ("synchronized @sideEffects(Contained) object BadAnnOrder { isolated var x: Int := 0 } fn main() {}", "annotations must appear before 'synchronized' (e.g. '@sideEffects(Contained) synchronized object ...')", 1, 14),
            ("public @sideEffects(Contained) synchronized object BadVisOrder { isolated var x: Int := 0 } fn main() {}", "annotations must appear before 'public' (e.g. '@sideEffects(Pure) public fn ...')", 1, 8),
            ("fn main() { let synchronized := 1 }", "'synchronized' is a reserved keyword and cannot be used as variable name", 1, 17),
        ]
        for item in badSyntaxCases {
            await assertParseError(
                item.source,
                message: item.message,
                expectedLine: item.line,
                expectedColumn: item.column
            )
        }
    }

    // MARK: - 2. Mandatory @sideEffects(Contained) & Purity

    func testMandatorySideEffectsAndPurityBans() async throws {
        // Unannotated synchronized object defaults to @sideEffects(Contained), so println is rejected.
        let unannotatedSyncConsoleRejected = """
        synchronized object Counter {
            isolated var v: Int := 0
            public fn log() { println(self.v) }
        }
        fn main() {}
        """
        await assertCompileError(unannotatedSyncConsoleRejected, containing: "IO.Console")

        // Synchronized object can opt in to non-blocking Outside effects such as Time, while Blocking/IO.Console+Blocking and Globals are rejected.
        let timeOptInAccepted = """
        @sideEffects(Time)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn stamp() -> Int64 { return std.time.unixTimestampMs() }
        }
        fn main() {
            let c := Counter()
            println(c.stamp() > 0)
        }
        """
        try await assertEqualAsync(try await run(timeOptInAccepted), "true\n")

        let ioBlockingRejected = """
        @sideEffects(IO.Console, Blocking)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn log() { println(self.v) }
        }
        fn main() {}
        """
        await assertCompileError(ioBlockingRejected, containing: "Blocking")

        let globalsRejected = """
        @sideEffects(Globals)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(globalsRejected, containing: "Globals")

        let pureHeader = """
        @sideEffects(Pure)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(pureHeader, containing: "@sideEffects(Pure)")

        let pureMethod = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            @sideEffects(Pure)
            public fn get() -> Int { return self.v }
        }
        fn main() {}
        """
        await assertCompileError(pureMethod, containing: "@sideEffects(Pure)")

        let pureInit = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int
            @sideEffects(Pure)
            public fn init(v: Int) { self.v := v }
        }
        fn main() {}
        """
        await assertCompileError(pureInit, containing: "@sideEffects(Pure)")

        let pureCallerMethodRejected = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn get() -> Int { return self.v }
        }
        @sideEffects(Pure) fn read(c: sync mut ptr Counter) -> Int { return c.get() }
        fn main() {}
        """
        await assertCompileError(pureCallerMethodRejected, containing: "Sync.Read")

        let pureCallerConstructRejected = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        @sideEffects(Pure) fn make() -> sync mut ptr Counter { return Counter() }
        fn main() {}
        """
        await assertCompileError(pureCallerConstructRejected, containing: "non-pure")

        let transitiveStateRejected = """
        var globalCounter: Int := 0
        @sideEffects(Globals) fn bumpGlobal() { globalCounter := globalCounter + 1 }
        @sideEffects(Globals) fn relay() { bumpGlobal() }
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var v: Int := 0
            public mutating fn work() { relay() }
        }
        fn main() {}
        """
        await assertCompileError(transitiveStateRejected, containing: "Globals")

        let immutableGlobalAndPureCallbackAllowed = """
        let SCALE: Int := 10

        @sideEffects(Contained)
        synchronized object Box {
            public let tag: String := "ok"
            isolated var value: Int := 3

            public mutating fn apply(f: @sideEffects(Pure) (Int) -> Int) {
                self.value := f(self.value) + SCALE
            }

            public fn get() -> Int = self.value
        }

        @sideEffects(Pure) fn double(n: Int) -> Int = n * 2
        @sideEffects(Pure) fn readTag(b: sync mut ptr Box) -> String = b.tag

        fn main() {
            let b := Box()
            b.apply(double)
            println(readTag(b))
            println(b.get())
        }
        """
        try await assertEqualAsync(try await run(immutableGlobalAndPureCallbackAllowed), "ok\n16\n")
    }

    // MARK: - 3. Shared Semantics, Mutability, Pointers, Equality & Printing

    func testSharedReferenceInteriorMutabilityAndDisallowedOps() async throws {
        let sharedBehavior = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0

            public mutating fn inc() {
                self.v := self.v + 1
            }

            public fn get() -> Int = self.v

            public mutating fn selfHandle() -> sync mut ptr Counter {
                return self
            }

            public fn constSelfHandle() -> sync const ptr Counter {
                return self
            }
        }

        fn bumpParam(c: sync mut ptr Counter) {
            c.inc()
        }

        fn main() {
            let c1 := Counter()
            let c2 := c1
            c1.inc()
            bumpParam(c2)
            let c3 := c1.selfHandle()
            c3.inc()
            println(c1.get())
            println(c2.get())
            println(c3.get())
        }
        """
        try await assertEqualAsync(try await run(sharedBehavior), "3\n3\n3\n")

        let nonMutatingCannotMutateSelf = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public mutating fn inc() { self.v := self.v + 1 }
            public fn bad() { self.inc() }
        }
        fn main() {}
        """
        await assertCompileError(nonMutatingCannotMutateSelf)

        let initEscapeRejected = """
        @sideEffects(Contained)
        synchronized object Sneaky {
            isolated var v: Int := 0
            public fn init() {
                self.v := 1
                let _ := self
            }
        }
        fn main() {}
        """
        await assertPointerError(initEscapeRejected)

        for ptrKind in [
            "single const ptr Counter",
            "single mut ptr Counter",
            "multiple const ptr Counter",
            "multiple mut ptr Counter",
            "view Counter",
            "mut Counter",
            "view (sync mut ptr Counter)",
            "mut (sync mut ptr Counter)",
            "view (sync const ptr Counter)",
            "mut (sync const ptr Counter)",
        ] {
            let badPtr = """
            @sideEffects(Contained)
            synchronized object Counter {
                isolated var v: Int := 0
            }
            fn f(p: \(ptrKind)) {}
            fn main() {}
            """
            await assertPointerError(badPtr)
        }

        // `sync mut ptr Counter` is the valid handle type for a synchronized object.
        let okSyncPtr = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        fn f(p: sync mut ptr Counter) {}
        fn main() {}
        """
        _ = try await run(okSyncPtr)

        let eqRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn main() {
            let a := Counter()
            let b := Counter()
            println(a == b)
        }
        """
        await assertCompileError(eqRejected)

        let compositeEqRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn main() {
            let a := [Counter()]
            let b := [Counter()]
            println(a == b)
        }
        """
        await assertCompileError(compositeEqRejected)

        let printRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn main() {
            let a := Counter()
            println(a)
        }
        """
        await assertCompileError(printRejected)
    }

    // MARK: - 4. Fields, Visibility, Resource & Member Bans

    func testFieldsVisibilityAndBannedMembers() async throws {
        let validFieldsAndLockFreeReads = """
        open std.collections

        struct Tag { code: Int }
        struct PtrCell { val: Int }

        @sideEffects(Contained)
        synchronized object Store {
            public let label: String
            public let tag: Tag
            isolated var items: Array<Int> := []
            isolated var ptrBox: single mut ptr PtrCell := PtrCell(val: 10)
            isolated var sharedCfg: multiple const ptr Tag

            public fn init(label: String, code: Int) {
                self.label := label
                self.tag := Tag(code: code)
                self.sharedCfg := Tag(code: code + 10)
            }

            public mutating fn push(v: Int) {
                self.items.add(v)
                self.ptrBox.val := self.ptrBox.val + v
            }

            public fn summary() -> Int = self.items.count() + self.ptrBox.val + self.sharedCfg.code

            public fn sameTag(other: sync mut ptr Store) -> Bool {
                // Reading public let on another instance of same type is lock-free and allowed
                return self.tag.code == other.tag.code
            }
        }

        fn main() {
            let s1 := Store("alpha", 7)
            let s2 := Store("beta", 7)
            s1.push(5)
            println(s1.label)
            println(s1.summary())
            println(s1.sameTag(s2))
        }
        """
        try await assertEqualAsync(try await run(validFieldsAndLockFreeReads), "alpha\n33\ntrue\n")

        let publicVarRejected = """
        @sideEffects(Contained)
        synchronized object Bad {
            public var x: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(publicVarRejected, containing: "public")

        let privateVarRejected = """
        @sideEffects(Contained)
        synchronized object Bad {
            private var x: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(privateVarRejected, containing: "private")

        let privateLetRejected = """
        @sideEffects(Contained)
        synchronized object Bad {
            private let x: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(privateLetRejected, containing: "private")

        let privateMethodRejected = """
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var x: Int := 0
            private fn helper() -> Int = self.x
        }
        fn main() {}
        """
        await assertCompileError(privateMethodRejected, containing: "private")

        let privateInitRejected = """
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var x: Int := 0
            private fn init() { self.x := 0 }
        }
        fn main() {}
        """
        await assertCompileError(privateInitRejected, containing: "private")

        let publicLetMutablePtrRejected = """
        @sideEffects(Contained)
        synchronized object Bad {
            public let p: single mut ptr Int := 0
        }
        fn main() {}
        """
        await assertCompileError(publicLetMutablePtrRejected, containing: "public let")

        let deinitBanned = """
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var x: Int := 0
            deinit {}
        }
        fn main() {}
        """
        await assertCompileError(deinitBanned, containing: "deinit")

        let operatorBanned = """
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var x: Int := 0
            public operator +(a: Self, b: Self) -> Int { return 0 }
        }
        fn main() {}
        """
        await assertCompileError(operatorBanned, containing: "operator")

        let deinitFieldBanned = """
        struct Res {
            x: Int
            deinit {}
        }
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var r: single const ptr Res := Res(x: 1)
        }
        fn main() {}
        """
        await assertCompileError(deinitFieldBanned, containing: "NoDeinit")

        let threadHandleFieldBanned = """
        @sideEffects(Contained)
        synchronized object Bad {
            isolated var h: single const ptr LiThreadHandle<Int>
            public fn init(take h: single const ptr LiThreadHandle<Int>) { self.h := take h }
        }
        fn main() {}
        """
        await assertCompileError(threadHandleFieldBanned, containing: "LiThreadHandle")
    }

    // MARK: - 5. Concurrency, Contention, Reentrancy & Exit Safety

    func testMultiThreadContentionAndIndependentInstances() async throws {
        let source = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var total: Int := 0

            public mutating fn increment() {
                self.total := self.total + 1
            }

            public fn get() -> Int = self.total
        }

        fn worker(c: sync mut ptr Counter, iterations: Int) {
            var i := 0
            while i < iterations {
                c.increment()
                i := i + 1
            }
        }

        fn main() {
            let c1 := Counter()
            let c2 := Counter()
            let h1 := std.threads.launch(invocation worker(c1, 250))
            let h2 := std.threads.launch(invocation worker(c1, 250))
            let h3 := std.threads.launch(invocation worker(c1, 250))
            let h4 := std.threads.launch(invocation worker(c2, 100))
            std.threads.join(take h1)
            std.threads.join(take h2)
            std.threads.join(take h3)
            std.threads.join(take h4)
            println(c1.get())
            println(c2.get())
        }
        """
        try await assertEqualAsync(try await run(source), "750\n100\n")
    }

    func testReentrancyEvalBeforeLockAndReturnSynchronizedFromThread() async throws {
        let source = """
        @sideEffects(Contained)
        synchronized object Accumulator {
            isolated var total: Int := 0

            public fn init(seed: Int) {
                self.total := seed
                // Reentrant call on self after definite initialization
                let _ := self.get()
            }

            public mutating fn add(n: Int) {
                if n <= 0 {
                    return
                }
                self.step(n)
            }

            // Omitted method visibility defaults to `isolated` (self-only & reentrant without re-locking)
            mutating fn step(remaining: Int) {
                if remaining <= 0 {
                    return
                }
                self.total := self.total + 1
                self.step(remaining - 1)
            }

            isolated fn readInternal() -> Int = self.total

            public fn get() -> Int = self.readInternal()
        }

        fn makeAndBump() -> sync mut ptr Accumulator {
            let a := Accumulator(seed: 5)
            a.add(10)
            return a
        }

        fn main() {
            let h := std.threads.launch(invocation makeAndBump())
            let acc := std.threads.join(take h)
            let other := Accumulator(seed: 20)
            // Evaluates `other.get()` and releases `other`'s monitor BEFORE locking `acc`
            acc.add(other.get())
            println(acc.get())
        }
        """
        try await assertEqualAsync(try await run(source), "35\n")
    }

    func testMonitorReleasedOnRuntimeError() async throws {
        // Directly verify monitor release on thrown error inside a synchronized method
        let source = """
        @sideEffects(Contained)
        synchronized object SafeBox {
            isolated var val: Int := 42

            public mutating fn maybeTrap(shouldFail: Bool) -> Int {
                self.val := self.val + 1
                if shouldFail {
                    panic("intentional failure")
                }
                return self.val
            }

            public fn get() -> Int = self.val
        }

        fn failOnWorker(box: sync mut ptr SafeBox) {
            let _ := box.maybeTrap(true)
        }

        fn main() {
            let box := SafeBox()
            let h := std.threads.launch(invocation failOnWorker(box))
            std.threads.join(take h)
        }
        """
        await assertThrowsAsync(try await run(source)) { error in
            guard let typedErr = error as? LilaRuntimeError,
                  case .threadError = typedErr.kind else {
                XCTFail("Expected threadError, got \(error)")
                return
            }
        }

        // Also unit-test LilaReentrantMonitor release under contention after exception
        let monitor = LilaReentrantMonitor()
        await monitor.lock(for: "t1")
        await monitor.lock(for: "t1") // reentrant depth 2
        monitor.unlock(for: "t1")
        monitor.unlock(for: "t1")
        let acquiredByT2 = Task {
            await monitor.lock(for: "t2")
            monitor.unlock(for: "t2")
            return true
        }
        let ok = await acquiredByT2.value
        XCTAssertTrue(ok)
    }

    // MARK: - 6. Deadlock Prevention

    func testDeadlockPreventionDirectTransitiveAndIndirect() async throws {
        let directOtherType = """
        @sideEffects(Contained)
        synchronized object B {
            isolated var x: Int := 1
            public fn get() -> Int = self.x
        }
        @sideEffects(Contained)
        synchronized object A {
            isolated var v: Int := 0
            public fn readB(b: sync mut ptr B) -> Int { return b.get() }
        }
        fn main() {}
        """
        await assertCompileError(directOtherType, containing: "Sync.Read")

        let directSameTypeOtherInstance = """
        @sideEffects(Contained)
        synchronized object Node {
            isolated var v: Int := 1
            public fn get() -> Int = self.v
            public fn sumWith(other: sync mut ptr Node) -> Int {
                return self.v + other.get()
            }
        }
        fn main() {}
        """
        await assertCompileError(directSameTypeOtherInstance, containing: "Sync.Read")

        let whereHelperCallingSync = """
        @sideEffects(Contained)
        synchronized object S {
            isolated var v: Int := 1
            public fn get() -> Int = self.v
            public fn viaWhere(other: sync mut ptr S) -> Int = peek(other)
            where
                fn peek(target: sync mut ptr S) -> Int = target.get()
        }
        fn main() {}
        """
        await assertCompileError(whereHelperCallingSync)

        let transitiveViaFreeAndObject = """
        @sideEffects(Contained)
        synchronized object Target {
            isolated var x: Int := 5
            public fn read() -> Int = self.x
        }

        @sideEffects(Contained)
        object Relay {
            public fn forward(t: sync mut ptr Target) -> Int = t.read()
        }

        @sideEffects(Contained)
        fn hop(r: Relay, t: sync mut ptr Target) -> Int = r.forward(t)

        @sideEffects(Contained)
        synchronized object Caller {
            isolated var v: Int := 0
            public fn run(t: sync mut ptr Target) -> Int {
                let r := Relay()
                return hop(r, t)
            }
        }
        fn main() {}
        """
        await assertCompileError(transitiveViaFreeAndObject, containing: "Sync.Read")

        let threadLaunchInsideSyncBanned = """
        @sideEffects(Pure) fn work() -> Int = 1
        @sideEffects(Contained)
        synchronized object Spawner {
            isolated var v: Int := 0
            public fn go() -> Int {
                let h := std.threads.launch(invocation work())
                return std.threads.join(take h)
            }
        }
        fn main() {}
        """
        await assertCompileError(threadLaunchInsideSyncBanned, containing: "Threads")

        // @sideEffects(Contained) callbacks and invocations are now allowed inside synchronized objects,
        // because Contained excludes Sync, Threads, Blocking, and Globals.
        let containedCallbackAndInvAllowed = """
        @sideEffects(Contained)
        synchronized object Runner {
            isolated var v: Int := 10
            public fn runCb(cb: @sideEffects(Contained) (Int) -> Int) -> Int {
                return cb(self.v)
            }
            public fn runInv(take inv: single const ptr @sideEffects(Contained) Invocation<Int>) -> Int {
                return execute(take inv)
            }
        }
        @sideEffects(Contained) fn doubleIt(x: Int) -> Int = x * 2
        fn main() {
            let r := Runner()
            println(r.runCb(doubleIt))
            println(r.runInv(invocation doubleIt(7)))
        }
        """
        try await assertEqualAsync(try await run(containedCallbackAndInvAllowed), "20\n14\n")

        // Unannotated callbacks/invocations (which permit Sync/Threads/Blocking) remain rejected.
        let unannotatedCallbackBanned = """
        @sideEffects(Contained)
        synchronized object Runner {
            isolated var v: Int := 0
            public fn run(cb: (Int) -> Int) -> Int {
                return cb(self.v)
            }
        }
        fn main() {}
        """
        await assertCompileError(unannotatedCallbackBanned, containing: "not permitted")

        let unannotatedExecuteBanned = """
        @sideEffects(Contained)
        synchronized object Runner {
            isolated var v: Int := 0
            public fn run(take inv: single const ptr Invocation<Int>) -> Int {
                return execute(take inv)
            }
        }
        fn main() {}
        """
        await assertCompileError(unannotatedExecuteBanned, containing: "not permitted")

        let genericSpecializationWithSyncRejected = """
        typespec Readable = object {
            fn get() -> Int
        }

        @sideEffects(Contained)
        synchronized object SyncItem implements Readable {
            isolated var v: Int := 9
            public fn get() -> Int = self.v
        }

        @sideEffects(Contained)
        synchronized object Holder<T: Readable> {
            isolated var item: T
            public fn init(item: T) { self.item := item }
            public fn readItem() -> Int { return self.item.get() }
        }

        fn main() {
            let h := Holder<sync mut ptr SyncItem>(item: SyncItem())
            println(h.readItem())
        }
        """
        await assertCompileError(genericSpecializationWithSyncRejected)
    }

    // MARK: - 7. Generics, Typespecs, Reflection, Comptime & REPL

    func testGenericsTypespecsReflectionComptimeAndREPL() async throws {
        let genericAndTypespecAndReflect = """
        open std.collections

        typespec Incrementable = object {
            mutating fn increment()
            fn getValue() -> Int
        }

        @sideEffects(Contained)
        public synchronized object BoundedQueue<T: NoDeinit> {
            public let name: String
            public let capacity: Int
            isolated var items: Array<T> := []

            public fn init(name: String, capacity: Int) {
                self.name := name
                self.capacity := capacity
            }

            public fn count() -> Int = self.items.count()

            public fn isFull() -> Bool = self.count() >= self.capacity

            public mutating fn tryPush(item: T) -> Bool {
                if self.isFull() { return false }
                self.items.add(item)
                return true
            }

            public mutating fn tryPop() -> Optional<T> {
                if self.items.isEmpty() { return None }
                return Some(self.items.remove(at: 0))
            }
        }

        @sideEffects(Contained)
        synchronized object AtomicCounter implements Incrementable {
            isolated var count: Int := 0
            public mutating fn increment() { self.count := self.count + 1 }
            public fn getValue() -> Int = self.count
        }

        object PlainObj {
            public var x: Int := 0
        }

        comptime {
            if not reflect.isSynchronized(AtomicCounter) or not reflect.isObject(AtomicCounter) {
                compileError("AtomicCounter should be synchronized object")
            }
            if not reflect.isSynchronized(BoundedQueue<Int>) {
                compileError("BoundedQueue<Int> should be synchronized")
            }
            if reflect.isSynchronized(PlainObj) or reflect.isSynchronized(Int) {
                compileError("PlainObj and Int must not be synchronized")
            }
            if reflect.kind(AtomicCounter) != "object" {
                compileError("kind should be object")
            }
            if reflect.isPure(AtomicCounter) {
                compileError("synchronized object cannot be pure")
            }
        }

        fn stepTwice<T: Incrementable>(target: T) -> Int {
            var local := target
            local.increment()
            local.increment()
            return local.getValue()
        }

        fn main() {
            let q := BoundedQueue<Int>(name: "ints", capacity: 2)
            let _ := q.tryPush(7)
            let c := AtomicCounter()
            println(stepTwice(c))
            match q.tryPop() {
                Some(popped) => { println(popped) }
                None => { println(-1) }
            }
        }
        """
        try await assertEqualAsync(try await run(genericAndTypespecAndReflect), "2\n7\n")

        let syncInUserCompositeRejected = """
        open std.collections

        @sideEffects(Contained)
        synchronized object AtomicCounter {
            isolated var count: Int := 0
        }

        @sideEffects(Contained)
        synchronized object BoundedQueue<T: NoDeinit> {
            isolated var items: Array<T> := []
        }

        fn main() {
            let _ := BoundedQueue<sync mut ptr AtomicCounter>()
        }
        """
        await assertCompileError(syncInUserCompositeRejected)

        let syncArrayInMain = """
        open std.collections

        @sideEffects(Contained)
        synchronized object AtomicCounter {
            isolated var count: Int := 0
            public mutating fn increment() { self.count := self.count + 1 }
            public fn getValue() -> Int = self.count
        }

        fn main() {
            var arr: Array<sync mut ptr AtomicCounter> := [AtomicCounter()]
            arr[0].increment()
            println(arr[0].getValue())
        }
        """
        try await assertEqualAsync(try await run(syncArrayInMain), "1\n")

        let equatableRejected = """
        @sideEffects(Contained)
        synchronized object BadEq implements Equatable {
            isolated var v: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(equatableRejected)

        let comptimeConstructRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        let c := comptime Counter()
        fn main() {}
        """
        await assertCompileError(comptimeConstructRejected)

        let globalSyncSource = """
        @sideEffects(Contained)
        synchronized object GlobalCounter {
            isolated var v: Int := 0
            public mutating fn inc() { self.v := self.v + 1 }
            public fn get() -> Int = self.v
        }

        let globalCounter := GlobalCounter()

        @sideEffects(Sync.Write)
        fn workerBump(c: sync mut ptr GlobalCounter) {
            c.inc()
        }

        fn main() {
            let h1 := std.threads.launch(invocation workerBump(globalCounter))
            let h2 := std.threads.launch(invocation workerBump(globalCounter))
            std.threads.join(take h1)
            std.threads.join(take h2)
            println(globalCounter.get())
        }
        """
        try await assertEqualAsync(try await run(globalSyncSource), "2\n")

        // Multi-turn REPL: synchronized object persistence and transitive deadlock check across turns
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            @sideEffects(Contained)
            synchronized object ReplCounter {
                isolated var v: Int := 0
                public mutating fn inc() { self.v := self.v + 1 }
                public fn get() -> Int = self.v
            }
            let rc := ReplCounter()
            @sideEffects(Globals.Read, Sync.Write)
            fn bumpRepl() { rc.inc() }
            """,
            session: env
        )
        let turn2 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            rc.inc()
            println(rc.get())
            """,
            session: env
        )
        XCTAssertEqual(turn2.output, "1\n")

        let badTurn = """
        @sideEffects(Contained)
        synchronized object BadRepl {
            isolated var x: Int := 0
            public mutating fn trigger() { bumpRepl() }
        }
        """
        await assertThrowsAsync(
            try await LilaRunner.runInteractiveAndCaptureOutput(source: badTurn, session: env)
        ) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted(_, let required, let allowed) = typedErr.kind else {
                XCTFail("Expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertTrue(required.contains("Sync.Write"), "got: \(required)")
            XCTAssertEqual(allowed, "Contained")
        }
    }

    func testPart2ASynchronizedRefinementsZeroBorrowsAndIsolatedObjectField() async throws {
        // 1. Zero borrows ever on synchronized object (public & isolated methods, generic <local? T>)
        let borrowRejections: [String] = [
            """
            @sideEffects(Contained)
            synchronized object Bad {
                isolated var x: Int := 0
                @lifetime(self)
                public fn viewX() -> view Int = self.x
            }
            fn main() {}
            """,
            """
            @sideEffects(Contained)
            synchronized object Bad {
                isolated var x: Int := 0
                @lifetime(mut self)
                isolated mutating fn mutX() -> mut Int {
                    let m: mut Int := mut self.x
                    return m
                }
            }
            fn main() {}
            """,
            """
            open std.collections
            @sideEffects(Contained)
            synchronized object Bad {
                isolated var xs: Array<Int> := [1, 2]
                public fn sliceX() -> local Slice<Int> = self.xs.asSlice()
            }
            fn main() {}
            """,
            """
            open std.collections
            @sideEffects(Contained)
            synchronized object Bad {
                isolated var xs: Array<Int> := [1, 2]
                isolated fn sliceX() -> local Slice<Int> = self.xs.asSlice()
            }
            fn main() {}
            """,
            """
            @sideEffects(Contained)
            synchronized object Bad<local? T> {
                isolated var v: T
                public fn init(v: T) { self.v := v }
                public fn get() -> T = self.v
            }
            fn main() {
                let x := 10
                let _ := Bad<view Int>(v: x)
            }
            """,
        ]
        for bad in borrowRejections {
            await assertThrowsAsync(try await run(bad)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .synchronizedObjectError = typedErr.kind else {
                    XCTFail("Expected synchronizedObjectError, got \(err)")
                    return
                }
            }
        }

        // 2. isolated methods on synchronized object: self-only + @sideEffects(Contained) / no @sideEffects(Pure)
        let crossInstanceIsoMethod = """
        @sideEffects(Contained)
        synchronized object S {
            isolated var x: Int := 1
            isolated fn helper() -> Int = self.x
            public fn bad(other: sync mut ptr S) -> Int = other.helper()
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(crossInstanceIsoMethod)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted(_, let req, _) = typedErr.kind else {
                XCTFail("Expected sideEffectNotPermitted (Sync.Read), got \(err)")
                return
            }
            XCTAssertEqual(req, "Sync.Read")
        }

        // Calling an isolated method on another instance outside a monitor still hits isolationError.
        let outsideIsoMethod = """
        @sideEffects(Contained)
        synchronized object S {
            isolated var x: Int := 1
            isolated fn helper() -> Int = self.x
        }
        @sideEffects(Sync.Read)
        fn badOutside(other: sync mut ptr S) -> Int = other.helper()
        fn main() {}
        """
        await assertThrowsAsync(try await run(outsideIsoMethod)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .isolationError = typedErr.kind else {
                XCTFail("Expected isolationError, got \(err)")
                return
            }
        }

        let pureIsoMethod = """
        @sideEffects(Contained)
        synchronized object S {
            isolated var x: Int := 1
            @sideEffects(Pure) isolated fn helper() -> Int = self.x
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(pureIsoMethod)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .synchronizedObjectError = typedErr.kind else {
                XCTFail("Expected synchronizedObjectError, got \(err)")
                return
            }
        }

        // 3. NoDeinit isolated object allowed as isolated field in synchronized object; deinit-bearing rejected
        let validIsoInSync = """
        @sideEffects(Contained)
        isolated object InnerState {
            var count: Int := 0
            public let tag: String
            public fn init(tag: String, seed: Int) {
                self.tag := tag
                self.count := seed
            }
            public mutating fn bump(delta: Int) {
                self.count := self.count + delta
            }
            public fn get() -> Int = self.count
        }

        @sideEffects(Contained)
        synchronized object SharedWorker {
            public let id: Int
            isolated var state: InnerState

            public fn init(id: Int, tag: String) {
                self.id := id
                self.state := InnerState(tag, id * 10)
            }

            isolated mutating fn step(d: Int) {
                self.state.bump(d)
            }

            public mutating fn advance(d: Int) {
                self.step(d)
            }

            public fn read() -> Int = self.state.get()
        }

        fn workerTask(w: sync mut ptr SharedWorker) -> Int {
            w.advance(5)
            return w.id
        }

        fn main() {
            let w := SharedWorker(3, "ok")
            let h := std.threads.launch(invocation workerTask(w))
            let wid := std.threads.join(take h)
            println(wid)
            println(w.id)
            println(w.read())
        }
        """
        try await assertEqualAsync(try await run(validIsoInSync), "3\n3\n35\n")

        let deinitIsoInSync = """
        isolated object InnerWithDeinit {
            var v: Int := 0
            deinit {}
        }
        @sideEffects(Contained)
        synchronized object BadSync {
            isolated var inner: InnerWithDeinit
            public fn init() { self.inner := InnerWithDeinit(v: 1) }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(deinitIsoInSync)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .synchronizedObjectError = typedErr.kind else {
                XCTFail("Expected synchronizedObjectError, got \(err)")
                return
            }
        }
    }

    // MARK: - 8. `sync const ptr T` Read-Only Monitor Handles

    func testSyncConstPtrAcceptDowngradeConcurrencyReflectionAndTypespecs() async throws {
        let downgradeAndUsage = """
        open std.collections

        typespec Readable = object {
            fn get() -> Int
        }

        typespec Incrementable = object {
            mutating fn increment()
            fn get() -> Int
        }

        @sideEffects(Contained)
        synchronized object Counter implements Readable, Incrementable {
            public let limit: Int
            isolated var v: Int := 0

            public fn init(v: Int, limit: Int) {
                self.v := v
                self.limit := limit
            }

            public mutating fn increment() {
                self.v := self.v + 1
            }

            public fn get() -> Int = self.v

            public fn constSelf() -> sync const ptr Counter {
                return self
            }
        }

        fn inspect(c: sync const ptr Counter) -> Int = c.get() + c.limit

        fn asConst(c: sync mut ptr Counter) -> sync const ptr Counter {
            return c
        }

        fn readViaTypespec<T: Readable>(x: T) -> Int = x.get()

        fn main() {
            let c := Counter(v: 1, limit: 10)
            let r1: sync const ptr Counter := c
            var rVar: sync const ptr Counter := c
            c.increment()
            rVar := c
            let r2 := asConst(c)
            let r3 := r1.constSelf()
            let opt: Optional<sync const ptr Counter> := Some(c)
            let res: Result<sync const ptr Counter, String> := Ok(c)
            let resErr: Result<Int, sync const ptr Counter> := Err(c)
            let arr: Array<sync const ptr Counter> := [c, r1]
            let fixed: FixedArray<sync const ptr Counter, 2> := [c, r2]
            let ownedArr: single mut ptr Array<sync const ptr Counter> := [c]
            var sum := 0
            for item in arr {
                sum := sum + item.get()
            }
            println(inspect(c))
            println(r1.get())
            println(rVar.limit)
            println(r3.get())
            println(arr[0].get())
            println(fixed[1].get())
            println(ownedArr[0].get())
            println(readViaTypespec(r1))
            println(sum)
            println(opt.isSome())
            println(res.isOk())
            println(resErr.isErr())
        }
        """
        let expectedDowngrade = """
        12
        2
        10
        2
        2
        2
        2
        2
        4
        true
        true
        true

        """
        try await assertEqualAsync(try await run(downgradeAndUsage), expectedDowngrade)

        let concurrencyAndReflect = """
        @sideEffects(Contained)
        synchronized object Counter {
            public let limit: Int
            isolated var v: Int := 0

            public fn init(v: Int, limit: Int) {
                self.v := v
                self.limit := limit
            }

            public mutating fn add(d: Int) {
                self.v := self.v + d
            }

            public fn get() -> Int = self.v
        }

        comptime {
            if reflect.pointerAccess(sync const ptr Counter) != ReflectPointerAccess.Sync {
                compileError("expected ReflectPointerAccess.Sync")
            }
            if not reflect.isPointer(sync const ptr Counter) {
                compileError("expected isPointer == true")
            }
            if reflect.isPointerMutable(sync const ptr Counter) {
                compileError("expected isPointerMutable(sync const ptr Counter) == false")
            }
            if not reflect.isPointerMutable(sync mut ptr Counter) {
                compileError("expected isPointerMutable(sync mut ptr Counter) == true")
            }
            if reflect.isFrozen(sync const ptr Counter) {
                compileError("expected isFrozen == false")
            }
            if reflect.isLocal(sync const ptr Counter) {
                compileError("expected isLocal == false")
            }
            if reflect.pointee(sync const ptr Counter) != reflect.typeOf(Counter) {
                compileError("expected pointee == Counter")
            }
            if reflect.name(sync const ptr Counter) != "sync const ptr Counter" {
                compileError("expected canonical name 'sync const ptr Counter'")
            }
            if reflect.isNoDeinit(sync const ptr Counter) != reflect.isNoDeinit(sync mut ptr Counter) {
                compileError("expected isNoDeinit parity")
            }
            if reflect.hasDeinit(sync const ptr Counter) != reflect.hasDeinit(sync mut ptr Counter) {
                compileError("expected hasDeinit parity")
            }
        }

        fn inspect(c: sync const ptr Counter) -> Int = c.get()

        fn main() {
            let c := Counter(v: 5, limit: 100)
            let r: sync const ptr Counter := c
            let h1 := std.threads.launch(invocation inspect(c))
            let v1 := std.threads.join(take h1)
            c.add(7)
            let h2 := std.threads.launch(invocation inspect(r))
            let v2 := std.threads.join(take h2)
            println(v1)
            println(v2)
        }
        """
        try await assertEqualAsync(try await run(concurrencyAndReflect), "5\n12\n")
    }

    func testSyncConstPtrRejections() async throws {
        // Invalid targets: non-synchronized types
        for badTarget in ["Int", "NormalObj"] {
            let src = """
            object NormalObj { public var x: Int := 0 }
            fn f(p: sync const ptr \(badTarget)) {}
            fn main() {}
            """
            await assertPointerError(src, containing: "synchronized object")
        }

        // Upgrade attempts: binding, parameter, return, non-mutating self leak
        let upgradeBinding = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn main() {
            let r: sync const ptr Counter := Counter()
            let m: sync mut ptr Counter := r
        }
        """
        await assertPointerError(upgradeBinding, containing: "Cannot convert read-only 'sync const ptr Counter' to 'sync mut ptr Counter'.")

        let upgradeParam = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn takeMut(c: sync mut ptr Counter) {}
        fn main() {
            let r: sync const ptr Counter := Counter()
            takeMut(r)
        }
        """
        await assertPointerError(upgradeParam, containing: "Cannot convert read-only 'sync const ptr Counter' to 'sync mut ptr Counter'.")

        let upgradeReturn = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn bad(r: sync const ptr Counter) -> sync mut ptr Counter {
            return r
        }
        fn main() {}
        """
        await assertPointerError(upgradeReturn, containing: "Cannot convert read-only 'sync const ptr Counter' to 'sync mut ptr Counter'.")

        let upgradeNonMutSelf = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn leakMut() -> sync mut ptr Counter { return self }
        }
        fn main() {}
        """
        await assertPointerError(upgradeNonMutSelf, containing: "Cannot convert read-only 'sync const ptr Counter' to 'sync mut ptr Counter'.")

        // Mutating calls on sync const ptr T (binding, subscript rvalue, call rvalue)
        for callExpr in [
            "r.increment()",
            "constCounters[0].increment()",
            "getConst(r).increment()",
        ] {
            let src = """
            @sideEffects(Contained)
            synchronized object Counter {
                isolated var v: Int := 0
                public mutating fn increment() { self.v := self.v + 1 }
            }
            fn getConst(r: sync const ptr Counter) -> sync const ptr Counter = r
            fn main() {
                let r: sync const ptr Counter := Counter()
                let constCounters: Array<sync const ptr Counter> := [r]
                \(callExpr)
            }
            """
            await assertPointerError(src, containing: "Cannot call mutating method 'increment' on read-only 'sync const ptr Counter'.")
        }

        // Typespec with mutating fn rejected on sync const ptr T
        let mutTypespecRejected = """
        typespec Incrementable = object {
            mutating fn increment()
        }
        @sideEffects(Contained)
        synchronized object Counter implements Incrementable {
            isolated var v: Int := 0
            public mutating fn increment() { self.v := self.v + 1 }
        }
        fn bump<T: Incrementable>(x: T) {
            var local := x
            local.increment()
        }
        fn main() {
            let r: sync const ptr Counter := Counter()
            bump(r)
        }
        """
        await assertCompileError(mutTypespecRejected)

        // No container covariance
        let arrayCovarianceRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn takeConstArr(a: Array<sync const ptr Counter>) {}
        fn main() {
            let a: Array<sync mut ptr Counter> := [Counter()]
            takeConstArr(a)
        }
        """
        await assertCompileError(arrayCovarianceRejected)

        let optCovarianceRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn takeConstOpt(o: Optional<sync const ptr Counter>) {}
        fn main() {
            let o: Optional<sync mut ptr Counter> := Some(Counter())
            takeConstOpt(o)
        }
        """
        await assertCompileError(optCovarianceRejected)

        let fixedCovarianceRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn takeConstFixed(a: FixedArray<sync const ptr Counter, 1>) {}
        fn main() {
            let a: FixedArray<sync mut ptr Counter, 1> := [Counter()]
            takeConstFixed(a)
        }
        """
        await assertCompileError(fixedCovarianceRejected)

        let resultCovarianceRejected = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        fn takeConstRes(r: Result<sync const ptr Counter, String>) {}
        fn main() {
            let r: Result<sync mut ptr Counter, String> := Ok(Counter())
            takeConstRes(r)
        }
        """
        await assertCompileError(resultCovarianceRejected)

        // Structural bans: user-defined composites
        for compositeDecl in [
            "struct S { c: sync const ptr Counter }",
            "union U = | A(c: sync const ptr Counter) | B",
            "object O { public var c: sync const ptr Counter }",
            "isolated object IO { var c: sync const ptr Counter }",
            "local struct LS { c: sync const ptr Counter }",
            "local object LO { public var c: sync const ptr Counter }",
            "@sideEffects(Contained) synchronized object SO { isolated var c: sync const ptr Counter }",
        ] {
            let src = """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            \(compositeDecl)
            fn main() {}
            """
            await assertPointerError(src)
        }

        // Behind single const ptr / multiple const ptr / link T / isolated field
        for bannedWrapper in [
            "fn f(p: single const ptr Array<sync const ptr Counter>) {}",
            "fn f(p: multiple const ptr Array<sync const ptr Counter>) {}",
            "isolated object Holder { var c: Array<sync const ptr Counter>\npublic fn init() { self.c := [] } }",
            "isolated object Holder { var l: link Array<sync const ptr Counter>\npublic fn init() { self.l := [] } }",
        ] {
            let src = """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            \(bannedWrapper)
            fn main() {}
            """
            await assertCompileError(src)
        }

        // Borrow bans on containers holding sync const ptr
        for borrowUse in [
            "let _ := constCounters.at(0)",
            "let _ := constCounters.slice(0, 1)",
            "let _ := constCounters.iter()",
            "for view c in constCounters {}",
            "for mut c in constCounters {}",
        ] {
            let src = """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            fn main() {
                var constCounters: Array<sync const ptr Counter> := [Counter()]
                \(borrowUse)
            }
            """
            await assertPointerError(src)
        }

        // Equality and print/println bans
        for opUse in [
            "let _ := r1 == r2",
            "let _ := r1 != r2",
            "println(r1)",
        ] {
            let src = """
            @sideEffects(Contained)
            synchronized object Counter { isolated var v: Int := 0 }
            fn main() {
                let r1: sync const ptr Counter := Counter()
                let r2: sync const ptr Counter := r1
                \(opUse)
            }
            """
            await assertCompileError(src)
        }

        // Deadlock prevention: calling other.get() on sync const ptr Other inside synchronized object method
        let deadlockOnConstPtr = """
        @sideEffects(Contained)
        synchronized object Other {
            isolated var v: Int := 1
            public fn get() -> Int = self.v
        }
        @sideEffects(Contained)
        synchronized object Caller {
            isolated var x: Int := 0
            public fn bad(other: sync const ptr Other) -> Int = self.x + other.get()
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(deadlockOnConstPtr)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted(_, let req, _) = typedErr.kind else {
                XCTFail("Expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Sync.Read")
        }
    }
}
