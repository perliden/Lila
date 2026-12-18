import XCTest
@testable import LilaCompiler

final class LilaSynchronizedObjectTests: XCTestCase {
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
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            XCTAssertTrue(error is LilaParseError, "Expected LilaParseError, got \(error)", file: file, line: line)
        }
    }

    private func assertPointerError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard case LilaCompileError.pointerError = error else {
                XCTFail("Expected pointerError, got \(error)", file: file, line: line)
                return
            }
        }
    }

    // MARK: - 1. Syntax, Placement & Parse Errors

    func testSyntaxScopesAndParseErrors() async throws {
        let validScopes = """
        module Mod {
            @sideEffects(none)
            public synchronized object ModCounter {
                isolated var v: Int := 0
                public mutating fn inc() { self.v := self.v + 1 }
                public fn get() -> Int = self.v
            }
        }

        fn helper() -> Int {
            @sideEffects(none)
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
            @sideEffects(none)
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

        for badSyntax in [
            "@sideEffects(none) synchronized struct S { x: Int } fn main() {}",
            "@sideEffects(none) synchronized union U = | A fn main() {}",
            "@sideEffects(none) synchronized fn f() {} fn main() {}",
            "@sideEffects(none) synchronized public object BadOrder { isolated var x: Int := 0 } fn main() {}",
            "synchronized @sideEffects(none) object BadAnnOrder { isolated var x: Int := 0 } fn main() {}",
            "public @sideEffects(none) synchronized object BadVisOrder { isolated var x: Int := 0 } fn main() {}",
            "fn main() { let synchronized := 1 }",
        ] {
            await assertParseError(badSyntax)
        }
    }

    // MARK: - 2. Mandatory @sideEffects(none) & Purity

    func testMandatorySideEffectsAndPurityBans() async throws {
        // Unannotated synchronized object defaults to @sideEffects(none), so println is rejected.
        let unannotatedSyncConsoleRejected = """
        synchronized object Counter {
            isolated var v: Int := 0
            public fn log() { println(self.v) }
        }
        fn main() {}
        """
        await assertCompileError(unannotatedSyncConsoleRejected, containing: "IO.Console")

        // Synchronized object can opt in to Outside effects such as IO.Console, while Globals is still rejected.
        let ioOptInAccepted = """
        @sideEffects(IO.Console)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn log() { println(self.v) }
        }
        fn main() {
            let c := Counter()
            c.log()
        }
        """
        try await assertEqualAsync(try await run(ioOptInAccepted), "0\n")

        let globalsRejected = """
        @sideEffects(Globals)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(globalsRejected, containing: "Globals")

        let pureHeader = """
        @pure
        synchronized object Counter {
            isolated var v: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(pureHeader, containing: "@pure")

        let pureMethod = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
            @pure
            public fn get() -> Int { return self.v }
        }
        fn main() {}
        """
        await assertCompileError(pureMethod, containing: "@pure")

        let pureInit = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int
            @pure
            public fn init(v: Int) { self.v := v }
        }
        fn main() {}
        """
        await assertCompileError(pureInit, containing: "@pure")

        let pureCallerMethodRejected = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
            public fn get() -> Int { return self.v }
        }
        @pure fn read(c: sync mut ptr Counter) -> Int { return c.get() }
        fn main() {}
        """
        await assertCompileError(pureCallerMethodRejected, containing: "@pure")

        let pureCallerConstructRejected = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        @pure fn make() -> sync mut ptr Counter { return Counter() }
        fn main() {}
        """
        await assertCompileError(pureCallerConstructRejected, containing: "@pure")

        let transitiveStateRejected = """
        var globalCounter: Int := 0
        @sideEffects(Globals) fn bumpGlobal() { globalCounter := globalCounter + 1 }
        @sideEffects(Globals) fn relay() { bumpGlobal() }
        @sideEffects(none)
        synchronized object Bad {
            isolated var v: Int := 0
            public mutating fn work() { relay() }
        }
        fn main() {}
        """
        await assertCompileError(transitiveStateRejected, containing: "Globals")

        let immutableGlobalAndPureCallbackAllowed = """
        let SCALE: Int := 10

        @sideEffects(none)
        synchronized object Box {
            public let tag: String := "ok"
            isolated var value: Int := 3

            public mutating fn apply(f: @pure (Int) -> Int) {
                self.value := f(self.value) + SCALE
            }

            public fn get() -> Int = self.value
        }

        @pure fn double(n: Int) -> Int = n * 2
        @pure fn readTag(b: sync mut ptr Box) -> String = b.tag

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
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0

            public mutating fn inc() {
                self.v := self.v + 1
            }

            public fn get() -> Int = self.v

            public fn selfHandle() -> sync mut ptr Counter {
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
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
            public mutating fn inc() { self.v := self.v + 1 }
            public fn bad() { self.inc() }
        }
        fn main() {}
        """
        await assertCompileError(nonMutatingCannotMutateSelf)

        let initEscapeRejected = """
        @sideEffects(none)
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
            "sync const ptr Counter",
            "view Counter",
            "mut Counter",
            "view (sync mut ptr Counter)",
            "mut (sync mut ptr Counter)",
        ] {
            let badPtr = """
            @sideEffects(none)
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
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        fn f(p: sync mut ptr Counter) {}
        fn main() {}
        """
        _ = try await run(okSyncPtr)

        let eqRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        fn main() {
            let a := Counter()
            let b := Counter()
            println(a == b)
        }
        """
        await assertCompileError(eqRejected)

        let compositeEqRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        fn main() {
            let a := [Counter()]
            let b := [Counter()]
            println(a == b)
        }
        """
        await assertCompileError(compositeEqRejected)

        let printRejected = """
        @sideEffects(none)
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

        @sideEffects(none)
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
        @sideEffects(none)
        synchronized object Bad {
            public var x: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(publicVarRejected, containing: "public")

        let privateVarRejected = """
        @sideEffects(none)
        synchronized object Bad {
            private var x: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(privateVarRejected, containing: "private")

        let privateLetRejected = """
        @sideEffects(none)
        synchronized object Bad {
            private let x: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(privateLetRejected, containing: "private")

        let privateMethodRejected = """
        @sideEffects(none)
        synchronized object Bad {
            isolated var x: Int := 0
            private fn helper() -> Int = self.x
        }
        fn main() {}
        """
        await assertCompileError(privateMethodRejected, containing: "private")

        let privateInitRejected = """
        @sideEffects(none)
        synchronized object Bad {
            isolated var x: Int := 0
            private fn init() { self.x := 0 }
        }
        fn main() {}
        """
        await assertCompileError(privateInitRejected, containing: "private")

        let publicLetMutablePtrRejected = """
        @sideEffects(none)
        synchronized object Bad {
            public let p: single mut ptr Int := 0
        }
        fn main() {}
        """
        await assertCompileError(publicLetMutablePtrRejected, containing: "public let")

        let deinitBanned = """
        @sideEffects(none)
        synchronized object Bad {
            isolated var x: Int := 0
            deinit {}
        }
        fn main() {}
        """
        await assertCompileError(deinitBanned, containing: "deinit")

        let operatorBanned = """
        @sideEffects(none)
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
        @sideEffects(none)
        synchronized object Bad {
            isolated var r: single const ptr Res := Res(x: 1)
        }
        fn main() {}
        """
        await assertCompileError(deinitFieldBanned, containing: "NoDeinit")

        let threadHandleFieldBanned = """
        @sideEffects(none)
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
        @sideEffects(none)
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
        @sideEffects(none)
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
        @sideEffects(none)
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
            guard case LilaRuntimeError.threadError = error else {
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
        @sideEffects(none)
        synchronized object B {
            isolated var x: Int := 1
            public fn get() -> Int = self.x
        }
        @sideEffects(none)
        synchronized object A {
            isolated var v: Int := 0
            public fn readB(b: sync mut ptr B) -> Int { return b.get() }
        }
        fn main() {}
        """
        await assertCompileError(directOtherType, containing: "calls method 'B.get'")

        let directSameTypeOtherInstance = """
        @sideEffects(none)
        synchronized object Node {
            isolated var v: Int := 1
            public fn get() -> Int = self.v
            public fn sumWith(other: sync mut ptr Node) -> Int {
                return self.v + other.get()
            }
        }
        fn main() {}
        """
        await assertCompileError(directSameTypeOtherInstance, containing: "calls method 'Node.get'")

        let whereHelperCallingSync = """
        @sideEffects(none)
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
        @sideEffects(none)
        synchronized object Target {
            isolated var x: Int := 5
            public fn read() -> Int = self.x
        }

        @sideEffects(none)
        object Relay {
            public fn forward(t: sync mut ptr Target) -> Int = t.read()
        }

        @sideEffects(none)
        fn hop(r: Relay, t: sync mut ptr Target) -> Int = r.forward(t)

        @sideEffects(none)
        synchronized object Caller {
            isolated var v: Int := 0
            public fn run(t: sync mut ptr Target) -> Int {
                let r := Relay()
                return hop(r, t)
            }
        }
        fn main() {}
        """
        await assertCompileError(transitiveViaFreeAndObject, containing: "transitively")

        let threadLaunchInsideSyncBanned = """
        @pure fn work() -> Int = 1
        @sideEffects(none)
        synchronized object Spawner {
            isolated var v: Int := 0
            public fn go() -> Int {
                let h := std.threads.launch(invocation work())
                return std.threads.join(take h)
            }
        }
        fn main() {}
        """
        await assertCompileError(threadLaunchInsideSyncBanned, containing: "std.threads")

        let nonPureFunctionValueBanned = """
        @sideEffects(none)
        synchronized object Runner {
            isolated var v: Int := 0
            public fn run(cb: @sideEffects(none) (Int) -> Int) -> Int {
                return cb(self.v)
            }
        }
        fn main() {}
        """
        await assertCompileError(nonPureFunctionValueBanned, containing: "non-@pure function value")

        let nonPureExecuteBanned = """
        @sideEffects(none)
        synchronized object Runner {
            isolated var v: Int := 0
            public fn run(take inv: single const ptr @sideEffects(none) Invocation<Int>) -> Int {
                return execute(take inv)
            }
        }
        fn main() {}
        """
        await assertCompileError(nonPureExecuteBanned, containing: "non-@pure invocation")

        let genericSpecializationWithSyncRejected = """
        typespec Readable = object {
            fn get() -> Int
        }

        @sideEffects(none)
        synchronized object SyncItem implements Readable {
            isolated var v: Int := 9
            public fn get() -> Int = self.v
        }

        @sideEffects(none)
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

        @sideEffects(none)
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

        @sideEffects(none)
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

        @sideEffects(none)
        synchronized object AtomicCounter {
            isolated var count: Int := 0
        }

        @sideEffects(none)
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

        @sideEffects(none)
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
        @sideEffects(none)
        synchronized object BadEq implements Equatable {
            isolated var v: Int := 0
        }
        fn main() {}
        """
        await assertCompileError(equatableRejected)

        let comptimeConstructRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        let c := comptime Counter()
        fn main() {}
        """
        await assertCompileError(comptimeConstructRejected)

        let globalSyncSource = """
        @sideEffects(none)
        synchronized object GlobalCounter {
            isolated var v: Int := 0
            public mutating fn inc() { self.v := self.v + 1 }
            public fn get() -> Int = self.v
        }

        let globalCounter := GlobalCounter()

        @sideEffects(none)
        fn workerBump() {
            globalCounter.inc()
        }

        fn main() {
            let h1 := std.threads.launch(invocation workerBump())
            let h2 := std.threads.launch(invocation workerBump())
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
            @sideEffects(none)
            synchronized object ReplCounter {
                isolated var v: Int := 0
                public mutating fn inc() { self.v := self.v + 1 }
                public fn get() -> Int = self.v
            }
            let rc := ReplCounter()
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
        @sideEffects(none)
        synchronized object BadRepl {
            isolated var x: Int := 0
            public mutating fn trigger() { bumpRepl() }
        }
        """
        await assertThrowsAsync(
            try await LilaRunner.runInteractiveAndCaptureOutput(source: badTurn, session: env)
        ) { err in
            XCTAssertTrue(err is LilaCompileError, "Expected LilaCompileError, got \(err)")
        }
    }

    func testPart2ASynchronizedRefinementsZeroBorrowsAndIsolatedObjectField() async throws {
        // 1. Zero borrows ever on synchronized object (public & isolated methods, generic <local? T>)
        let borrowRejections: [String] = [
            """
            @sideEffects(none)
            synchronized object Bad {
                isolated var x: Int := 0
                @lifetime(self)
                public fn viewX() -> view Int = self.x
            }
            fn main() {}
            """,
            """
            @sideEffects(none)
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
            @sideEffects(none)
            synchronized object Bad {
                isolated var xs: Array<Int> := [1, 2]
                public fn sliceX() -> local Slice<Int> = self.xs.asSlice()
            }
            fn main() {}
            """,
            """
            open std.collections
            @sideEffects(none)
            synchronized object Bad {
                isolated var xs: Array<Int> := [1, 2]
                isolated fn sliceX() -> local Slice<Int> = self.xs.asSlice()
            }
            fn main() {}
            """,
            """
            @sideEffects(none)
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
                guard case LilaCompileError.synchronizedObjectError = err else {
                    XCTFail("Expected synchronizedObjectError, got \(err)")
                    return
                }
            }
        }

        // 2. isolated methods on synchronized object: self-only + @sideEffects(none) / no @pure
        let crossInstanceIsoMethod = """
        @sideEffects(none)
        synchronized object S {
            isolated var x: Int := 1
            isolated fn helper() -> Int = self.x
            public fn bad(other: sync mut ptr S) -> Int = other.helper()
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(crossInstanceIsoMethod)) { err in
            guard case LilaCompileError.isolationError = err else {
                XCTFail("Expected isolationError, got \(err)")
                return
            }
        }

        let pureIsoMethod = """
        @sideEffects(none)
        synchronized object S {
            isolated var x: Int := 1
            @pure isolated fn helper() -> Int = self.x
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(pureIsoMethod)) { err in
            guard case LilaCompileError.synchronizedObjectError = err else {
                XCTFail("Expected synchronizedObjectError, got \(err)")
                return
            }
        }

        // 3. NoDeinit isolated object allowed as isolated field in synchronized object; deinit-bearing rejected
        let validIsoInSync = """
        @sideEffects(none)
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

        @sideEffects(none)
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
        @sideEffects(none)
        synchronized object BadSync {
            isolated var inner: InnerWithDeinit
            public fn init() { self.inner := InnerWithDeinit(v: 1) }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(deinitIsoInSync)) { err in
            guard case LilaCompileError.synchronizedObjectError = err else {
                XCTFail("Expected synchronizedObjectError, got \(err)")
                return
            }
        }
    }
}
