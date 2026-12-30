import XCTest
@testable import LilaCompiler

final class LilaIsolationTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertIsolationError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case let .isolationError(msg) = typedErr.kind else {
                XCTFail("Expected LilaCompileError.isolationError, got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(msg.contains(sub), "Expected '\(msg)' to contain '\(sub)'", file: file, line: line)
            }
        }
    }

    private func assertPointerError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .pointerError = typedErr.kind else {
                XCTFail("Expected pointerError, got: \(error)", file: file, line: line)
                return
            }
        }
    }

    // MARK: - Section 2: Parsing, Visibility & Field Type Validation

    func testIsolatedParsingAndInvalidPlacements() async throws {
        // Explicit and default isolated fields, private methods, public init
        let validSource = """
        object Vault {
            isolated var secret: Int := 1
            var implicitIso: Int := 2
            private var shared: Int := 3
            public let tag: String := "v"
            fn helper() -> Int { return self.secret + self.implicitIso + self.shared }
            public fn read() -> Int { return self.helper() }
        }
        fn main() {
            let v := Vault()
            println(v.read())
        }
        """
        try await assertEqualAsync(try await run(validSource), "6\n")

        // Mutually exclusive modifiers rejected
        assertParseError("object A { isolated private var x: Int := 0 }", messageContaining: "'isolated', 'private', and 'public' are mutually exclusive visibility modifiers", expectedLine: 1, expectedColumn: 21, file: #filePath, line: #line)
        assertParseError("object A { public isolated var x: Int := 0 }", messageContaining: "'isolated', 'private', and 'public' are mutually exclusive visibility modifiers", expectedLine: 1, expectedColumn: 19, file: #filePath, line: #line)
        // Valid placements of `isolated` on methods; invalid placements rejected
        _ = try parseLila(source: "object A { isolated fn f() {} }")
        _ = try parseLila(source: "object A { isolated mutating fn f() {} }")
        assertParseError("object A { isolated fn init() {} }", messageContaining: "'isolated' cannot be used on 'init'", expectedLine: 1, expectedColumn: 12, file: #filePath, line: #line)
        assertParseError("object A { isolated operator +(a: Self, b: Self) -> Self { return a } }", messageContaining: "'isolated' cannot be used on 'operator' declarations", expectedLine: 1, expectedColumn: 12, file: #filePath, line: #line)
        assertParseError("object A { isolated type Item = Int }", messageContaining: "visibility modifier cannot be used on associated type binding", expectedLine: 1, expectedColumn: 21, file: #filePath, line: #line)
        assertParseError("struct S { isolated x: Int }", messageContaining: "'isolated' can only be used on object fields, not struct fields", expectedLine: 1, expectedColumn: 12, file: #filePath, line: #line)
        assertParseError("isolated let g: Int := 1", messageContaining: "'isolated' can only be used on object fields/methods or on 'isolated object'", expectedLine: 1, expectedColumn: 1, file: #filePath, line: #line)
        assertParseError("fn main() { isolated var x: Int := 1 }", messageContaining: "'isolated' can only be used on object fields/methods or on 'isolated object'", expectedLine: 1, expectedColumn: 13, file: #filePath, line: #line)
        assertParseError("typespec T = object { isolated var x: Int }", messageContaining: "typespec requirements cannot be marked 'isolated'", expectedLine: 1, expectedColumn: 23, file: #filePath, line: #line)
        assertParseError("typespec T = object { isolated fn f() }", messageContaining: "typespec requirements cannot be marked 'isolated'", expectedLine: 1, expectedColumn: 23, file: #filePath, line: #line)
    }

    func testMultipleConstPtrAllowedInIsolatedFieldsAndSyncForbidden() async throws {
        // Under V2 §4.3, deeply immutable `multiple const ptr` is allowed inside `isolated` fields
        // (and returnable without isolation provenance), while `sync mut ptr` is rejected.
        let allowedIsolatedMultiple = """
        open std.collections
        struct Node { v: Int }
        struct Wrap { p: multiple const ptr Node }
        object Inner { private var p: multiple const ptr Node }
        union Link = | None | Some(p: multiple const ptr Node)
        newtype WrappedPtr = multiple const ptr Node
        alias NodePtr = WrappedPtr

        object Holder {
            isolated var direct: multiple const ptr Node
            isolated var w: Wrap
            isolated var inner: Inner
            isolated var link: Link
            isolated var nodes: Array<multiple const ptr Node>
            isolated var aliasW: NodePtr

            public fn readDirect() -> multiple const ptr Node { return self.direct }
        }
        fn main() {
            let n: multiple const ptr Node := Node(v: 42)
            let h := Holder(
                direct: n,
                w: Wrap(p: n),
                inner: Inner(p: n),
                link: Link.Some(p: n),
                nodes: [n],
                aliasW: WrappedPtr(n)
            )
            let out := h.readDirect()
            println(out.v)
        }
        """
        try await assertEqualAsync(try await run(allowedIsolatedMultiple), "42\n")

        // sync mut ptr is still rejected in isolated fields (and all user composites)
        let syncInIsolated = """
        @effects(Contained)
        synchronized object SyncC { isolated var v: Int := 0 }
        object Holder {
            isolated var c: sync mut ptr SyncC
        }
        fn main() {}
        """
        await assertPointerError(syncInIsolated)
    }

    func testAutoGeneratedConstructorOwnershipTransfer() async throws {
        // Fresh allocation and `takes` both work in auto-generated constructor
        let validAutoInit = """
        struct Data { v: Int }
        struct Pair { p: single mut ptr Data }
        object Worker {
            isolated var buf: single mut ptr Data
            isolated var pair: Pair
            public fn sum() -> Int {
                return self.buf.v + self.pair.p.v
            }
        }
        fn main() {
            var d: single mut ptr Data := Data(v: 10)
            let w := Worker(buf: take d, pair: Pair(p: Data(v: 32)))
            println(w.sum())
        }
        """
        try await assertEqualAsync(try await run(validAutoInit), "42\n")

        // Passing existing single mut ptr without `take` fails
        let missingTakes = """
        struct Data { v: Int }
        object Worker {
            isolated var buf: single mut ptr Data
        }
        fn main() {
            var d: single mut ptr Data := Data(v: 10)
            let w := Worker(buf: d)
        }
        """
        await assertPointerError(missingTakes)

        // Passing existing non-copyable composite fails
        let copyNonCopyableComposite = """
        struct Data { v: Int }
        struct Pair { p: single mut ptr Data }
        object Worker {
            isolated var pair: Pair
        }
        fn main() {
            let p := Pair(p: Data(v: 1))
            let w := Worker(pair: p)
        }
        """
        await assertPointerError(copyNonCopyableComposite)
    }

    func testOperatorCannotAccessIsolatedFieldsOrNonCopyableOperands() async throws {
        let operatorIsolatedField = """
        object Vec {
            var x: Int
            public operator +(a: Self, b: Self) -> Self {
                return Vec(x: a.x + b.x)
            }
        }
        fn main() {
            let v := Vec(x: 1) + Vec(x: 2)
        }
        """
        await assertIsolationError(operatorIsolatedField, containing: "not on parameter 'a'")

        let operatorNonCopyable = """
        struct Data { v: Int }
        object Box {
            isolated var p: single mut ptr Data
            public fn get() -> Int { return self.p.v }
            public operator +(a: Self, b: Self) -> Int {
                return a.get() + b.get()
            }
        }
        fn main() {
            let a := Box(p: Data(v: 1))
            let b := Box(p: Data(v: 2))
            println(a + b)
        }
        """
        try await assertEqualAsync(try await run(operatorNonCopyable), "3\n")
    }

    // MARK: - Section 3: Per-Instance Boundary, Acquisition, Multiple Ptr, Equality

    func testPerInstanceLiteralSelfRule() async throws {
        // Direct access on another instance parameter rejected
        let otherParam = """
        object Counter {
            isolated var count: Int := 0
            public mutating fn merge(other: Counter) {
                self.count := self.count + other.count
            }
        }
        fn main() {}
        """
        await assertIsolationError(otherParam, containing: "only be accessed on 'self'")

        // Chained access on self.next.count rejected
        let chainedSelf = """
        object Counter {
            isolated var count: Int := 0
            private var next: multiple const ptr Counter
            public mutating fn mergeNext() {
                self.count := self.count + self.next.count
            }
        }
        fn main() {}
        """
        await assertIsolationError(chainedSelf, containing: "only be accessed on 'self'")

        // Interacting with another instance via method is allowed
        let viaMethod = """
        object Counter {
            isolated var count: Int := 0
            public fn getValue() -> Int { return self.count }
            public mutating fn merge(other: Counter) {
                self.count := self.count + other.getValue()
            }
        }
        fn main() {
            var a := Counter(count: 10)
            let b := Counter(count: 32)
            a.merge(b)
            println(a.getValue())
        }
        """
        try await assertEqualAsync(try await run(viaMethod), "42\n")
    }

    func testExclusiveAcquisitionAndDefaultSinglePtrInit() async throws {
        let source = """
        struct Buffer { size: Int }
        object Worker {
            isolated var buf: single mut ptr Buffer := Buffer(size: 10)

            public fn init(take buf: single mut ptr Buffer) {
                self.buf := take buf
            }

            public mutating fn replace(take next: single mut ptr Buffer) {
                self.buf := take next
            }

            public mutating fn reset() {
                self.buf := Buffer(size: 99)
            }

            public fn size() -> Int {
                return self.buf.size
            }
        }
        fn main() {
            var b1: single mut ptr Buffer := Buffer(size: 20)
            var w := Worker(take b1)
            println(w.size())
            var b2: single mut ptr Buffer := Buffer(size: 30)
            w.replace(take b2)
            println(w.size())
            w.reset()
            println(w.size())
        }
        """
        try await assertEqualAsync(try await run(source), "20\n30\n99\n")
    }

    func testObjectsBehindMultiplePtrResourceBoundary() async throws {
        // Object with single ptr cannot be behind multiple const ptr
        let nonCopyableBehindMultiple = """
        struct Data { v: Int }
        object Holder {
            isolated var d: single mut ptr Data
        }
        fn main() {
            let p: multiple const ptr Holder := Holder(d: Data(v: 1))
        }
        """
        await assertPointerError(nonCopyableBehindMultiple)

        // Copyable object with isolated primitive field CAN be behind multiple const ptr
        let copyableBehindMultiple = """
        object Counter {
            isolated var n: Int := 5
            public fn get() -> Int { return self.n }
        }
        fn main() {
            let p: multiple const ptr Counter := Counter()
            println(p.get())
        }
        """
        try await assertEqualAsync(try await run(copyableBehindMultiple), "5\n")
    }

    func testStructuralEqualityAndPrintOnIsolatedObjects() async throws {
        let source = """
        object Counter {
            isolated var n: Int := 0
        }
        fn main() {
            let a := Counter(n: 7)
            let b := Counter(n: 7)
            let c := Counter(n: 8)
            println(a == b)
            println(a != c)
        }
        """
        try await assertEqualAsync(try await run(source), "true\ntrue\n")
    }

    // MARK: - Section 4 & 5: Whitelist, Non-Escape, Scoped Local Borrows, Exclusivity

    func testNonEscapeWhitelistViolations() async throws {
        // Returning isolated single ptr
        let returnPtr = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            public fn leak() -> single mut ptr Data {
                return self.data
            }
        }
        fn main() {}
        """
        await assertIsolationError(returnPtr, containing: "cannot be returned")

        // Moving out of isolated field via take rejected
        let takesField = """
        struct Data { v: Int }
        fn consume(take p: single mut ptr Data) {}
        object Holder {
            isolated var data: single mut ptr Data
            public mutating fn steal() {
                consume(take self.data)
            }
        }
        fn main() {}
        """
        await assertPointerError(takesField)

        // Assigning isolated single ptr to a public/private field of self
        let assignToPublicField = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            public var leaked: single mut ptr Data
            public mutating fn escape() {
                self.leaked := self.data
            }
        }
        fn main() {}
        """
        await assertIsolationError(assignToPublicField, containing: "cannot be stored in field")

        // Storing isolated single ptr in global variable
        let assignToGlobal = """
        struct Data { v: Int }
        var globalData: single mut ptr Data := Data(v: 0)
        @effects(Globals)
        object Holder {
            isolated var data: single mut ptr Data
            public fn leak() {
                globalData := self.data
            }
        }
        fn main() {}
        """
        await assertIsolationError(assignToGlobal, containing: "global variable")

        // Capturing view in escapable erased closure escapes local scope
        let nestedFuncCapture = """
        struct Data { v: Int }
        fn useLocal(d: view Data) -> Int {
            let inner: single const ptr @effects(Pure) () -> Int := @effects(Pure) fn [d] () -> Int {
                return d.v
            }
            return inner()
        }
        fn main() {}
        """
        await assertPointerError(nestedFuncCapture)
    }

    func testScopedLocalAccessAndReadOnlyDowngrade() async throws {
        let validLocalBorrows = """
        struct Data { v: Int }
        fn readVal(d: view Data) -> Int { return d.v }
        fn bumpVal(d: mut Data) { d.v := d.v + 1 }
        fn readAlias(a: view Data, b: view Data) -> Int {
            let a2 := a
            return a2.v + b.v
        }
        object Holder {
            isolated var data: single mut ptr Data
            isolated var count: Int := 10

            public fn inspect() -> Int {
                return readVal(self.data) + readAlias(self.data, self.data)
            }

            public mutating fn increment() {
                bumpVal(mut self.data)
            }
        }
        fn main() {
            var h := Holder(data: Data(v: 5))
            println(h.inspect())
            h.increment()
            println(h.inspect())
        }
        """
        try await assertEqualAsync(try await run(validLocalBorrows), "15\n18\n")

        // Non-mutating method cannot lend `isolated var data: single mut ptr Data` as `mut`
        let readOnlyMethodMutBorrow = """
        struct Data { v: Int }
        fn bumpVal(d: mut Data) { d.v := d.v + 1 }
        object Holder {
            isolated var data: single mut ptr Data
            public fn illegalBump() {
                bumpVal(mut self.data)
            }
        }
        fn main() {}
        """
        await assertPointerError(readOnlyMethodMutBorrow)

        // Non-mutating method cannot directly mutate through isolated single mut ptr field
        let readOnlyMethodDirectWrite = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            public fn illegalWrite() {
                self.data.v := 99
            }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(readOnlyMethodDirectWrite)) { error in
            XCTAssertEqual(error as? LilaCompileError, .mutatingInNonMutatingMethod(member: "v"))
        }
    }

    func testReceiverAwareExclusivity() async throws {
        // Mutating method receiver overlaps `self.data`
        let mutatingMethodOverlap = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            mutating fn modify(d: view Data) {
                self.data.v := d.v + 1
            }
            public mutating fn trigger() {
                self.modify(self.data)
            }
        }
        fn main() {}
        """
        await assertPointerError(mutatingMethodOverlap)

        // `clobber(mut self, self.data)` overlaps
        let selfAndFieldOverlap = """
        struct Data { v: Int }
        fn clobber(h: mut Holder, d: view Data) {}
        object Holder {
            isolated var data: single mut ptr Data
            public mutating fn trigger() {
                clobber(mut self, self.data)
            }
        }
        fn main() {}
        """
        await assertPointerError(selfAndFieldOverlap)
    }

    // MARK: - Section 6 & 8: Transitive Path Isolation, Containers, `self`, `newtype`, `match`

    func testTransitivePathIsolationThroughPublicNestedField() async throws {
        let validNested = """
        struct Employee { id: Int }
        object Department {
            public var lead: single mut ptr Employee
        }
        fn viewEmp(e: view Employee) -> Int { return e.id }
        object Company {
            isolated var eng: Department
            public fn leadId() -> Int {
                return viewEmp(self.eng.lead)
            }
        }
        fn main() {
            let c := Company(eng: Department(lead: Employee(id: 77)))
            println(c.leadId())
        }
        """
        try await assertEqualAsync(try await run(validNested), "77\n")

        // Cannot leak `self.eng.lead` even though `lead` is public on `Department`
        let leakNested = """
        struct Employee { id: Int }
        object Department {
            public var lead: single mut ptr Employee
        }
        object Company {
            isolated var eng: Department
            public fn leak() -> single mut ptr Employee {
                return self.eng.lead
            }
        }
        fn main() {}
        """
        await assertIsolationError(leakNested, containing: "self.eng.lead")
    }

    func testBuffersAndMatchNonCopyableChecks() async throws {
        // Array<Int> in isolated field works
        let isolatedIntArray = """
        open std.collections
        object Bag {
            isolated var items: Array<Int>
            public fn sum() -> Int {
                var total := 0
                for x in self.items {
                    total := total + x
                }
                return total
            }
        }
        fn main() {
            let b := Bag(items: [10, 20, 12])
            println(b.sum())
        }
        """
        try await assertEqualAsync(try await run(isolatedIntArray), "42\n")

        // Array<single mut ptr Data>.get() rejected while array itself can hold single ptrs
        let arrayOfSinglePtr = """
        open std.collections
        struct Data { v: Int }
        fn main() {
            var a: Array<single mut ptr Data> := [Data(v: 1)]
            let _ := a.get(0)
        }
        """
        await assertPointerError(arrayOfSinglePtr)

        // Read-only borrow match on isolated non-copyable union succeeds without escaping `p`
        let matchIsolatedUnionOk = """
        struct Data { v: Int }
        union OptData = | None | Some(p: single mut ptr Data)
        object Holder {
            isolated var opt: OptData
            public fn read() -> Int {
                match self.opt {
                    None => { return 0 }
                    Some(p) => { return p.v }
                }
            }
        }
        fn main() {
            let h := Holder(opt: OptData.Some(p: Data(v: 7)))
            println(h.read())
        }
        """
        try await assertEqualAsync(try await run(matchIsolatedUnionOk), "7\n")

        // Escaping payload from read-only match on isolated union is rejected
        let matchIsolatedUnionLeak = """
        struct Data { v: Int }
        union OptData = | None | Some(p: single mut ptr Data)
        object Holder {
            isolated var opt: OptData
            public fn leak() -> single mut ptr Data {
                match self.opt {
                    None => { return Data(v: 0) }
                    Some(p) => { return take p }
                }
            }
        }
        fn main() {}
        """
        await assertPointerError(matchIsolatedUnionLeak)
    }

    func testNewtypeCannotStripIsolation() async throws {
        let wrapIsolated = """
        struct Data { v: Int }
        newtype SecretData = single mut ptr Data
        object Holder {
            isolated var data: single mut ptr Data
            public fn wrap() -> SecretData {
                return SecretData(self.data)
            }
        }
        fn main() {}
        """
        await assertIsolationError(wrapIsolated, containing: "cannot be wrapped in newtype")
    }

    func testSelfCopyableVsNonCopyable() async throws {
        // Copyable object can return `self`
        let copyableSelf = """
        object Counter {
            isolated var n: Int := 0
            public fn clone() -> Counter {
                return self
            }
            public fn get() -> Int { return self.n }
        }
        fn main() {
            let a := Counter(n: 9)
            let b := a.clone()
            println(b.get())
        }
        """
        try await assertEqualAsync(try await run(copyableSelf), "9\n")

        // Non-copyable object with isolated single ptr cannot return `self`
        let nonCopyableSelf = """
        struct Data { v: Int }
        object Holder {
            isolated var d: single mut ptr Data
            public fn clone() -> Holder {
                return self
            }
        }
        fn main() {}
        """
        await assertIsolationError(nonCopyableSelf, containing: "cannot be returned")
    }

    // MARK: - Section 9 & 10: Generics & Factory Return Values

    func testGenericObjectWithIsolatedFieldTwoPassCheck() async throws {
        // Box<Int> succeeds
        let boxInt = """
        object Box<T> {
            var value: T
            public fn get() -> T {
                return self.value
            }
        }
        fn main() {
            let b := Box<Int>(value: 42)
            println(b.get())
        }
        """
        try await assertEqualAsync(try await run(boxInt), "42\n")

        // Box<multiple const ptr Data> allowed at monomorphization (Frozen allowed in isolated fields)
        let boxMultiplePtr = """
        struct Data { v: Int }
        object Box<T> {
            var value: T
            public fn get() -> T { return self.value }
        }
        fn main() {
            let p: multiple const ptr Data := Data(v: 9)
            let b := Box<multiple const ptr Data>(value: p)
            println(b.get().v)
        }
        """
        try await assertEqualAsync(try await run(boxMultiplePtr), "9\n")

        // Box<single mut ptr Data> rejected when get() attempts to return isolated single ptr
        let boxSinglePtr = """
        struct Data { v: Int }
        object Box<T> {
            var value: T
            public fn get() -> T {
                return self.value
            }
        }
        fn main() {
            let b := Box<single mut ptr Data>(value: Data(v: 1))
        }
        """
        await assertIsolationError(boxSinglePtr, containing: "cannot be returned")
    }

    func testGenericFunctionWithLocalPtrAndFactoryReturnValues() async throws {
        let source = """
        struct Data { v: Int }
        fn readGeneric<T>(x: view T) -> Bool {
            return true
        }
        fn cloneData(src: view Data) -> single mut ptr Data {
            return Data(v: src.v * 2)
        }
        object Factory {
            public fn make(v: Int) -> single mut ptr Data {
                return Data(v: v)
            }
        }
        object Worker {
            isolated var data: single mut ptr Data
            isolated var factory: Factory

            private fn makeOwn() -> single mut ptr Data {
                return Data(v: 100)
            }

            public mutating fn rebuild() -> Bool {
                let ok := readGeneric(self.data)
                self.data := cloneData(self.data)
                let doubled := self.data.v
                self.data := self.factory.make(doubled + 1)
                return ok
            }

            public mutating fn reset() {
                self.data := self.makeOwn()
            }

            public fn get() -> Int { return self.data.v }
        }
        fn main() {
            var w := Worker(data: Data(v: 20), factory: Factory())
            let ok := w.rebuild()
            println(ok)
            println(w.get())
            w.reset()
            println(w.get())
        }
        """
        try await assertEqualAsync(try await run(source), "true\n41\n100\n")
    }

    // MARK: - Section 12: Compile-Time Definite Initialization & Cleanup

    func testInitDefiniteInitializationAcrossBranches() async throws {
        // Both branches initialize field -> valid
        let bothBranches = """
        object Pair {
            isolated let x: Int
            public fn init(flag: Bool) {
                if flag {
                    self.x := 10
                } else {
                    self.x := 20
                }
            }
            public fn get() -> Int { return self.x }
        }
        fn main() {
            let a := Pair(true)
            let b := Pair(false)
            println(a.get() + b.get())
        }
        """
        try await assertEqualAsync(try await run(bothBranches), "30\n")

        // Only one branch initializes -> compile error
        let oneBranchOnly = """
        object Pair {
            isolated let x: Int
            public fn init(flag: Bool) {
                if flag {
                    self.x := 10
                }
            }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(oneBranchOnly)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Pair", field: "x"))
        }

        // Reading self.x before initialization -> compile error
        let readBeforeInit = """
        object Pair {
            isolated var x: Int
            public fn init() {
                let y := self.x
                self.x := y
            }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(readBeforeInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Pair", field: "x"))
        }

        // Borrowing self.x before initialization -> compile error
        let borrowBeforeInit = """
        fn peek(v: view Int) {}
        object Pair {
            isolated var x: Int
            public fn init() {
                peek(self.x)
                self.x := 1
            }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(borrowBeforeInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Pair", field: "x"))
        }

        // Assigning `let` field inside a loop in `init` -> compile error
        let letInLoop = """
        object Pair {
            isolated let x: Int
            public fn init() {
                for i in 1..2 {
                    self.x := i
                }
                self.x := 3
            }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(letInLoop)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Pair", field: "x"))
        }
    }

    func testStructDeinitNonLeakAndRuntimeCleanupTraversal() async throws {
        // struct deinit cannot move out of field via take
        let deinitLeak = """
        struct Data { v: Int }
        var escaped: single mut ptr Data := Data(v: 0)
        struct Guard {
            p: single mut ptr Data
            deinit {
                escaped := take p
            }
        }
        fn main() {}
        """
        await assertPointerError(deinitLeak)

        // Deterministic cleanup traverses into object fields and union active variants
        let cleanupOrder = """
        struct Tag {
            id: Int
            deinit {
                println(id)
            }
        }
        union MaybeTag = | Empty | Held(t: Tag)
        object Holder {
            isolated var tag: Tag
            isolated var opt: MaybeTag
        }
        fn main() {
            if true {
                let h := Holder(tag: Tag(id: 1), opt: Held(t: Tag(id: 2)))
            }
            println(99)
        }
        """
        let output = try await run(cleanupOrder)
        XCTAssertTrue(output.contains("1\n"))
        XCTAssertTrue(output.contains("2\n"))
        XCTAssertTrue(output.hasSuffix("99\n"))
    }

    // MARK: - Section 16: Compile-Time Reflection (.isIsolated)

    func testReflectionIsIsolated() async throws {
        let source = """
        struct Plain { a: Int }
        object Sample {
            var implicitIso: Int := 1
            isolated let explicitIso: Int := 2
            private var priv: Int := 3
            public let pub: Int := 4
        }
        comptime {
            let sf := reflect.fields(Plain)
            if sf.get(0).isIsolated() {
                compileError("struct field should not be isolated")
            }
            let of := reflect.fields(Sample)
            if not of.get(0).isIsolated() or of.get(0).isPublic() {
                compileError("implicitIso flags mismatch")
            }
            if not of.get(1).isIsolated() or of.get(1).isPublic() {
                compileError("explicitIso flags mismatch")
            }
            if of.get(2).isIsolated() or of.get(2).isPublic() {
                compileError("priv flags mismatch")
            }
            if of.get(3).isIsolated() or not of.get(3).isPublic() {
                compileError("pub flags mismatch")
            }
        }
        fn main() {
            println("ok")
        }
        """
        try await assertEqualAsync(try await run(source), "ok\n")
    }

    // MARK: - Section 17: Nov 24 Pointers, Object Deinit, Freeze, and Loop Exclusivity

    func testNov24PointersAndObjectDeinitWithIsolation() async throws {
        // Object with isolated resource fields + deinit: runs own deinit before reverse-order field cleanup
        let objectDeinitOrder = """
        struct Tag {
            id: Int
            deinit { println(id) }
        }
        @effects(IO.Console, Blocking)
        object Box {
            isolated let first: Tag
            isolated var second: single mut ptr Tag
            deinit {
                println(self.first.id * 10 + self.second.id)
            }
        }
        fn main() {
            if true {
                let b: single const ptr Box := Box(first: Tag(id: 1), second: Tag(id: 2))
                println(0)
            }
            println(99)
        }
        """
        try await assertEqualAsync(try await run(objectDeinitOrder), "0\n12\n2\n1\n99\n")

        // `self` escape inside init or object deinit (even when holding isolated fields)
        let selfEscapeInit = """
        struct Data { v: Int }
        fn takeObj(take g: single mut ptr Guard) {}
        object Guard {
            isolated var d: single mut ptr Data
            public fn init(take d: single const ptr Data) {
                self.d := Data(v: 1)
                takeObj(take self)
            }
        }
        fn main() {}
        """
        await assertPointerError(selfEscapeInit)

        let selfEscapeDeinit = """
        struct Data { v: Int }
        var leaked: single mut ptr Guard := Guard()
        object Guard {
            isolated var d: single mut ptr Data
            public fn init() { self.d := Data(v: 1) }
            deinit {
                let leak: single mut ptr Guard := self
            }
        }
        fn main() {}
        """
        await assertPointerError(selfEscapeDeinit)

        // `take self.iso` in object deinit rejected
        let takesFieldInObjDeinit = """
        struct Data { v: Int }
        fn consume(take d: single mut ptr Data) {}
        object Guard {
            isolated var d: single mut ptr Data
            deinit {
                consume(take self.d)
            }
        }
        fn main() {}
        """
        await assertPointerError(takesFieldInObjDeinit)

        // Explicit `single mut ptr` on isolated field + temporary passed without marker to init(take ...)
        let explicitPtrAndTempInit = """
        struct Data { v: Int }
        object Worker {
            isolated var data: single mut ptr Data
            public fn init(take data: single mut ptr Data) {
                self.data := take data
            }
            public fn value() -> Int { return self.data.v }
        }
        fn main() {
            let w := Worker(Data(v: 55))
            println(w.value())
        }
        """
        try await assertEqualAsync(try await run(explicitPtrAndTempInit), "55\n")

        // Freeze Frozen object with isolated primitive field -> allowed; deinit / single mut ptr -> rejected
        let freezeCopyableIsolated = """
        object Counter {
            isolated var n: Int := 7
            public fn get() -> Int { return self.n }
        }
        fn main() {
            var s: single mut ptr Counter := Counter()
            var m: multiple const ptr Counter := take s
            println(m.get())
        }
        """
        try await assertEqualAsync(try await run(freezeCopyableIsolated), "7\n")

        let freezeDeinitObject = """
        object Guard {
            isolated let id: Int
            deinit {}
        }
        fn main() {
            var g: single mut ptr Guard := Guard(id: 1)
            var m: multiple const ptr Guard := take g
        }
        """
        await assertPointerError(freezeDeinitObject)

        let freezeIsolatedPtrObject = """
        struct Data { v: Int }
        object Holder {
            isolated var d: single mut ptr Data
        }
        fn main() {
            var h: single mut ptr Holder := Holder(d: Data(v: 1))
            var m: multiple const ptr Holder := take h
        }
        """
        await assertPointerError(freezeIsolatedPtrObject)

        // `var a := d` on `view` aliasing isolated borrow works read-only and cannot escape
        let varLocalViewAlias = """
        struct Data { v: Int }
        fn readTwo(d: view Data) -> Int {
            var a := d
            var b := d
            return a.v + b.v
        }
        object Holder {
            isolated var d: single mut ptr Data
            public fn total() -> Int {
                return readTwo(self.d)
            }
        }
        fn main() {
            let h := Holder(d: Data(v: 21))
            println(h.total())
        }
        """
        try await assertEqualAsync(try await run(varLocalViewAlias), "42\n")

        let varLocalViewEscape = """
        struct Data { v: Int }
        fn badHelper(d: view Data) -> multiple const ptr Data {
            var a := d
            return a
        }
        object Holder {
            isolated var d: single mut ptr Data
            public fn leak() -> multiple const ptr Data {
                return badHelper(self.d)
            }
        }
        fn main() {}
        """
        await assertPointerError(varLocalViewEscape)

        // `for x in self.items` on isolated `single mut ptr Array<Int>` works read-only; mutation inside loop rejected
        let forOverIsolatedPtrOk = """
        open std.collections
        object Bag {
            isolated var items: single mut ptr Array<Int>
            public fn sum() -> Int {
                var total := 0
                for x in self.items {
                    total := total + x
                }
                return total
            }
        }
        fn main() {
            let b := Bag(items: [10, 20, 12])
            println(b.sum())
        }
        """
        try await assertEqualAsync(try await run(forOverIsolatedPtrOk), "42\n")

        let forOverIsolatedPtrMutate = """
        open std.collections
        fn bumpArr(a: mut Array<Int>) { a.add(9) }
        object Bag {
            isolated var items: single mut ptr Array<Int>
            public mutating fn bad() {
                for x in self.items {
                    bumpArr(mut self.items)
                }
            }
        }
        fn main() {}
        """
        await assertPointerError(forOverIsolatedPtrMutate)
    }
}
