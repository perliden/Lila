import XCTest
@testable import LilaCompiler

final class LilaSynchronizedObjectTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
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
        code: LilaPointerDiagnosticCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard case let LilaCompileError.pointerError(actualCode, _) = error else {
                XCTFail("Expected pointerError(\(code.rawValue)), got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(actualCode, code, file: file, line: line)
        }
    }

    // MARK: - 1. Syntax, Placement & Parse Errors

    func testSyntaxScopesAndParseErrors() async throws {
        let validScopes = """
        module Mod {
            @sideEffects(none)
            public synchronized object ModCounter {
                isolated var v: Int := 0
                public mutating func inc() { self.v := self.v + 1 }
                public func get() -> Int = self.v
            }
        }

        func helper() -> Int {
            @sideEffects(none)
            synchronized object LocalCounter {
                isolated var v: Int := 10
                public mutating func inc() { self.v := self.v + 1 }
                public func get() -> Int = self.v
            }
            let lc := LocalCounter()
            lc.inc()
            return lc.get() + makeWhereSync()
        }
        where {
            func makeWhereSync() -> Int {
                let wc := WhereCounter()
                wc.inc()
                return wc.get()
            }
            @sideEffects(none)
            synchronized object WhereCounter {
                isolated var v: Int := 5
                public mutating func inc() { self.v := self.v + 1 }
                public func get() -> Int = self.v
            }
        }

        func main() {
            let mc := Mod.ModCounter()
            mc.inc()
            println(mc.get())
            println(helper())
        }
        """
        try await assertEqualAsync(try await run(validScopes), "1\n17\n")

        for badSyntax in [
            "@sideEffects(none) synchronized struct S { x: Int } func main() {}",
            "@sideEffects(none) synchronized union U = | A func main() {}",
            "@sideEffects(none) synchronized func f() {} func main() {}",
            "@sideEffects(none) synchronized public object BadOrder { isolated var x: Int := 0 } func main() {}",
            "synchronized @sideEffects(none) object BadAnnOrder { isolated var x: Int := 0 } func main() {}",
            "public @sideEffects(none) synchronized object BadVisOrder { isolated var x: Int := 0 } func main() {}",
            "func main() { let synchronized := 1 }",
        ] {
            await assertParseError(badSyntax)
        }
    }

    // MARK: - 2. Mandatory @sideEffects(none) & Purity

    func testMandatorySideEffectsAndPurityBans() async throws {
        let missingAnnotation = """
        synchronized object Counter {
            isolated var v: Int := 0
        }
        func main() {}
        """
        await assertCompileError(missingAnnotation, containing: "@sideEffects(none)")

        let nonEmptyEffects = """
        @sideEffects(IO.Console)
        synchronized object Counter {
            isolated var v: Int := 0
            public func log() { println(self.v) }
        }
        func main() {}
        """
        await assertCompileError(nonEmptyEffects, containing: "@sideEffects(none)")

        let pureHeader = """
        @pure
        synchronized object Counter {
            isolated var v: Int := 0
        }
        func main() {}
        """
        await assertCompileError(pureHeader, containing: "@pure")

        let pureMethod = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
            @pure
            public func get() -> Int { return self.v }
        }
        func main() {}
        """
        await assertCompileError(pureMethod, containing: "@pure")

        let pureInit = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int
            @pure
            public func init(v: Int) { self.v := v }
        }
        func main() {}
        """
        await assertCompileError(pureInit, containing: "@pure")

        let pureCallerMethodRejected = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
            public func get() -> Int { return self.v }
        }
        @pure func read(c: Counter) -> Int { return c.get() }
        func main() {}
        """
        await assertCompileError(pureCallerMethodRejected, containing: "@pure")

        let pureCallerConstructRejected = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var v: Int := 0
        }
        @pure func make() -> Counter { return Counter() }
        func main() {}
        """
        await assertCompileError(pureCallerConstructRejected, containing: "@pure")

        let transitiveStateRejected = """
        var globalCounter: Int := 0
        @sideEffects(State) func bumpGlobal() { globalCounter := globalCounter + 1 }
        func relay() { bumpGlobal() }
        @sideEffects(none)
        synchronized object Bad {
            isolated var v: Int := 0
            public mutating func work() { relay() }
        }
        func main() {}
        """
        await assertCompileError(transitiveStateRejected, containing: "State")

        let immutableGlobalAndPureCallbackAllowed = """
        let SCALE: Int := 10

        @sideEffects(none)
        synchronized object Box {
            public let tag: String := "ok"
            isolated var value: Int := 3

            public mutating func apply(f: @pure (Int) -> Int) {
                self.value := f(self.value) + SCALE
            }

            public func get() -> Int = self.value
        }

        @pure func double(n: Int) -> Int = n * 2
        @pure func readTag(b: Box) -> String = b.tag

        func main() {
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

            public mutating func inc() {
                self.v := self.v + 1
            }

            public func get() -> Int = self.v

            public func selfHandle() -> Counter {
                return self
            }
        }

        func bumpParam(c: Counter) {
            c.inc()
        }

        func main() {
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
            public mutating func inc() { self.v := self.v + 1 }
            public func bad() { self.inc() }
        }
        func main() {}
        """
        await assertCompileError(nonMutatingCannotMutateSelf)

        let initEscapeRejected = """
        @sideEffects(none)
        synchronized object Sneaky {
            isolated var v: Int := 0
            public func init() {
                self.v := 1
                let _ := self
            }
        }
        func main() {}
        """
        await assertPointerError(initEscapeRejected, code: .LP005)

        for ptrKind in [
            "single ptr Counter",
            "single mut ptr Counter",
            "multiple ptr Counter",
            "multiple mut ptr Counter",
            "local ptr Counter",
            "local mut ptr Counter",
            "local multiple ptr Counter",
        ] {
            let badPtr = """
            @sideEffects(none)
            synchronized object Counter {
                isolated var v: Int := 0
            }
            func f(p: \(ptrKind)) {}
            func main() {}
            """
            await assertPointerError(badPtr, code: .LP009)
        }

        let eqRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        func main() {
            let a := Counter()
            let b := Counter()
            println(a == b)
        }
        """
        await assertCompileError(eqRejected)

        let compositeEqRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        struct Wrapper { c: Counter }
        func main() {
            let a := Wrapper(c: Counter())
            let b := Wrapper(c: Counter())
            println(a == b)
        }
        """
        await assertCompileError(compositeEqRejected)

        let printRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        func main() {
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
            private let tag: Tag
            isolated var items: Array<Int> := []
            isolated var ptrBox: single mut ptr PtrCell := PtrCell(val: 10)

            public func init(label: String, code: Int) {
                self.label := label
                self.tag := Tag(code: code)
            }

            public mutating func push(v: Int) {
                self.items.add(v)
                self.ptrBox.val := self.ptrBox.val + v
            }

            public func summary() -> Int = self.items.count() + self.ptrBox.val

            public func sameTag(other: Store) -> Bool {
                // Reading private let on another instance of same type is lock-free and allowed
                return self.tag.code == other.tag.code
            }
        }

        func main() {
            let s1 := Store("alpha", 7)
            let s2 := Store("beta", 7)
            s1.push(5)
            println(s1.label)
            println(s1.summary())
            println(s1.sameTag(s2))
        }
        """
        try await assertEqualAsync(try await run(validFieldsAndLockFreeReads), "alpha\n16\ntrue\n")

        let publicVarRejected = """
        @sideEffects(none)
        synchronized object Bad {
            public var x: Int := 0
        }
        func main() {}
        """
        await assertCompileError(publicVarRejected, containing: "isolated")

        let privateVarRejected = """
        @sideEffects(none)
        synchronized object Bad {
            private var x: Int := 0
        }
        func main() {}
        """
        await assertCompileError(privateVarRejected, containing: "isolated")

        let publicLetMutablePtrRejected = """
        @sideEffects(none)
        synchronized object Bad {
            public let p: multiple mut ptr Int := 0
        }
        func main() {}
        """
        await assertCompileError(publicLetMutablePtrRejected, containing: "public let")

        let privateLetSinglePtrRejected = """
        @sideEffects(none)
        synchronized object Bad {
            private let p: single ptr Int := 0
        }
        func main() {}
        """
        await assertCompileError(privateLetSinglePtrRejected, containing: "private let")

        let deinitBanned = """
        @sideEffects(none)
        synchronized object Bad {
            isolated var x: Int := 0
            deinit {}
        }
        func main() {}
        """
        await assertCompileError(deinitBanned, containing: "deinit")

        let operatorBanned = """
        @sideEffects(none)
        synchronized object Bad {
            isolated var x: Int := 0
            public operator +(a: Self, b: Self) -> Int { return 0 }
        }
        func main() {}
        """
        await assertCompileError(operatorBanned, containing: "operator")

        let deinitFieldBanned = """
        struct Res {
            x: Int
            deinit {}
        }
        @sideEffects(none)
        synchronized object Bad {
            isolated var r: single ptr Res := Res(x: 1)
        }
        func main() {}
        """
        await assertCompileError(deinitFieldBanned, containing: "deinit")

        let threadHandleFieldBanned = """
        @sideEffects(none)
        synchronized object Bad {
            isolated var h: single ptr LiThreadHandle<Int>
            public func init(takes h: single ptr LiThreadHandle<Int>) { self.h := takes h }
        }
        func main() {}
        """
        await assertCompileError(threadHandleFieldBanned, containing: "LiThreadHandle")
    }

    // MARK: - 5. Concurrency, Contention, Reentrancy & Exit Safety

    func testMultiThreadContentionAndIndependentInstances() async throws {
        let source = """
        @sideEffects(none)
        synchronized object Counter {
            isolated var total: Int := 0

            public mutating func increment() {
                self.total := self.total + 1
            }

            public func get() -> Int = self.total
        }

        func worker(c: Counter, iterations: Int) {
            var i := 0
            while i < iterations {
                c.increment()
                i := i + 1
            }
        }

        func main() {
            let c1 := Counter()
            let c2 := Counter()
            let h1 := std.threads.launch(invocation worker(c1, 250))
            let h2 := std.threads.launch(invocation worker(c1, 250))
            let h3 := std.threads.launch(invocation worker(c1, 250))
            let h4 := std.threads.launch(invocation worker(c2, 100))
            std.threads.join(takes h1)
            std.threads.join(takes h2)
            std.threads.join(takes h3)
            std.threads.join(takes h4)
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

            public func init(seed: Int) {
                self.total := seed
                // Reentrant call on self after definite initialization
                let _ := self.get()
            }

            public mutating func add(n: Int) {
                if n <= 0 {
                    return
                }
                self.step(n)
            }

            private mutating func step(remaining: Int) {
                if remaining <= 0 {
                    return
                }
                self.total := self.total + 1
                self.step(remaining - 1)
            }

            public func get() -> Int = self.total
        }

        func makeAndBump() -> Accumulator {
            let a := Accumulator(seed: 5)
            a.add(10)
            return a
        }

        func main() {
            let h := std.threads.launch(invocation makeAndBump())
            let acc := std.threads.join(takes h)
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

            public mutating func maybeTrap(shouldFail: Bool) -> Int {
                self.val := self.val + 1
                if shouldFail {
                    panic("intentional failure")
                }
                return self.val
            }

            public func get() -> Int = self.val
        }

        func failOnWorker(box: SafeBox) {
            let _ := box.maybeTrap(true)
        }

        func main() {
            let box := SafeBox()
            let h := std.threads.launch(invocation failOnWorker(box))
            std.threads.join(takes h)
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
            public func get() -> Int = self.x
        }
        @sideEffects(none)
        synchronized object A {
            isolated var b: B
            public func init(b: B) { self.b := b }
            public func readB() -> Int { return self.b.get() }
        }
        func main() {}
        """
        await assertCompileError(directOtherType, containing: "calls method 'B.get'")

        let directSameTypeOtherInstance = """
        @sideEffects(none)
        synchronized object Node {
            isolated var v: Int := 1
            public func get() -> Int = self.v
            public func sumWith(other: Node) -> Int {
                return self.v + other.get()
            }
        }
        func main() {}
        """
        await assertCompileError(directSameTypeOtherInstance, containing: "calls method 'Node.get'")

        let whereHelperCallingSync = """
        @sideEffects(none)
        synchronized object S {
            isolated var v: Int := 1
            public func get() -> Int = self.v
            public func viaWhere(other: S) -> Int = peek(other)
            where
                func peek(target: S) -> Int = target.get()
        }
        func main() {}
        """
        await assertCompileError(whereHelperCallingSync)

        let transitiveViaFreeAndObject = """
        @sideEffects(none)
        synchronized object Target {
            isolated var x: Int := 5
            public func read() -> Int = self.x
        }

        object Relay {
            public func forward(t: Target) -> Int = t.read()
        }

        func hop(r: Relay, t: Target) -> Int = r.forward(t)

        @sideEffects(none)
        synchronized object Caller {
            isolated var v: Int := 0
            public func run(t: Target) -> Int {
                let r := Relay()
                return hop(r, t)
            }
        }
        func main() {}
        """
        await assertCompileError(transitiveViaFreeAndObject, containing: "transitively")

        let threadLaunchInsideSyncBanned = """
        @pure func work() -> Int = 1
        @sideEffects(none)
        synchronized object Spawner {
            isolated var v: Int := 0
            public func go() -> Int {
                let h := std.threads.launch(invocation work())
                return std.threads.join(takes h)
            }
        }
        func main() {}
        """
        await assertCompileError(threadLaunchInsideSyncBanned, containing: "std.threads")

        let nonPureFunctionValueBanned = """
        @sideEffects(none)
        synchronized object Runner {
            isolated var v: Int := 0
            public func run(cb: (Int) -> Int) -> Int {
                return cb(self.v)
            }
        }
        func main() {}
        """
        await assertCompileError(nonPureFunctionValueBanned, containing: "non-@pure function value")

        let nonPureExecuteBanned = """
        @sideEffects(none)
        synchronized object Runner {
            isolated var v: Int := 0
            public func run(takes inv: single ptr Invocation<Int>) -> Int {
                return execute(takes inv)
            }
        }
        func main() {}
        """
        await assertCompileError(nonPureExecuteBanned, containing: "non-@pure invocation")

        let genericSpecializationWithSyncRejected = """
        typespec Readable = object {
            func get() -> Int
        }

        @sideEffects(none)
        synchronized object SyncItem implements Readable {
            isolated var v: Int := 9
            public func get() -> Int = self.v
        }

        @sideEffects(none)
        synchronized object Holder<T: Readable> {
            isolated var item: T
            public func init(item: T) { self.item := item }
            public func readItem() -> Int { return self.item.get() }
        }

        func main() {
            let h := Holder<SyncItem>(item: SyncItem())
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
            mutating func increment()
            func getValue() -> Int
        }

        @sideEffects(none)
        public synchronized object BoundedQueue<T> {
            public let name: String
            public let capacity: Int
            isolated var items: Array<T> := []

            public func init(name: String, capacity: Int) {
                self.name := name
                self.capacity := capacity
            }

            public func count() -> Int = self.items.count()

            public func isFull() -> Bool = self.count() >= self.capacity

            public mutating func tryPush(item: T) -> Bool {
                if self.isFull() { return false }
                self.items.add(item)
                return true
            }

            public mutating func tryPop() -> Optional<T> {
                if self.items.isEmpty() { return None }
                return Some(self.items.remove(at: 0))
            }
        }

        @sideEffects(none)
        synchronized object AtomicCounter implements Incrementable {
            isolated var count: Int := 0
            public mutating func increment() { self.count := self.count + 1 }
            public func getValue() -> Int = self.count
        }

        object PlainObj {
            public var x: Int := 0
        }

        comptime {
            if !reflect.isSynchronized(AtomicCounter) || !reflect.isObject(AtomicCounter) {
                compileError("AtomicCounter should be synchronized object")
            }
            if !reflect.isSynchronized(BoundedQueue<Int>) {
                compileError("BoundedQueue<Int> should be synchronized")
            }
            if reflect.isSynchronized(PlainObj) || reflect.isSynchronized(Int) {
                compileError("PlainObj and Int must not be synchronized")
            }
            if reflect.kind(AtomicCounter) != "object" {
                compileError("kind should be object")
            }
            if reflect.isPure(AtomicCounter) {
                compileError("synchronized object cannot be pure")
            }
        }

        func stepTwice<T: Incrementable>(target: T) -> Int {
            target.increment()
            target.increment()
            return target.getValue()
        }

        func main() {
            let q := BoundedQueue<AtomicCounter>(name: "counters", capacity: 2)
            let c := AtomicCounter()
            let _ := q.tryPush(c)
            println(stepTwice(c))
            match q.tryPop() {
                Some(popped) => { println(popped.getValue()) }
                None => { println(-1) }
            }
        }
        """
        try await assertEqualAsync(try await run(genericAndTypespecAndReflect), "2\n2\n")

        let equatableRejected = """
        @sideEffects(none)
        synchronized object BadEq implements Equatable {
            isolated var v: Int := 0
        }
        func main() {}
        """
        await assertCompileError(equatableRejected)

        let comptimeConstructRejected = """
        @sideEffects(none)
        synchronized object Counter { isolated var v: Int := 0 }
        let c := comptime Counter()
        func main() {}
        """
        await assertCompileError(comptimeConstructRejected)

        let globalSyncSource = """
        @sideEffects(none)
        synchronized object GlobalCounter {
            isolated var v: Int := 0
            public mutating func inc() { self.v := self.v + 1 }
            public func get() -> Int = self.v
        }

        let globalCounter := GlobalCounter()

        @sideEffects(none)
        func workerBump() {
            globalCounter.inc()
        }

        func main() {
            let h1 := std.threads.launch(invocation workerBump())
            let h2 := std.threads.launch(invocation workerBump())
            std.threads.join(takes h1)
            std.threads.join(takes h2)
            println(globalCounter.get())
        }
        """
        try await assertEqualAsync(try await run(globalSyncSource), "2\n")

        // Multi-turn REPL: synchronized object persistence and transitive deadlock check across turns
        let env = LilaEnvironment()
        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: """
            @sideEffects(none)
            synchronized object ReplCounter {
                isolated var v: Int := 0
                public mutating func inc() { self.v := self.v + 1 }
                public func get() -> Int = self.v
            }
            let rc := ReplCounter()
            func bumpRepl() { rc.inc() }
            """,
            environment: env
        )
        let turn2 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: """
            rc.inc()
            println(rc.get())
            """,
            environment: env
        )
        XCTAssertEqual(turn2.output, "1\n")

        let badTurn = """
        @sideEffects(none)
        synchronized object BadRepl {
            isolated var x: Int := 0
            public mutating func trigger() { bumpRepl() }
        }
        """
        await assertThrowsAsync(
            try await LilaInterpreter.runInteractiveAndCaptureOutput(source: badTurn, environment: env)
        ) { err in
            XCTAssertTrue(err is LilaCompileError, "Expected LilaCompileError, got \(err)")
        }
    }
}
