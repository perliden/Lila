import XCTest
@testable import LilaCompiler

final class LilaIsolationTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
    }

    private func assertIsolationError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard case let LilaCompileError.isolationError(msg) = error else {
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
        code: LilaPointerDiagnosticCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard case let LilaCompileError.pointerError(actualCode, _) = error else {
                XCTFail("Expected pointerError(\(code.rawValue)), got: \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(actualCode, code, file: file, line: line)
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
            func helper() -> Int { return self.secret + self.implicitIso + self.shared }
            public func read() -> Int { return self.helper() }
        }
        func main() {
            let v := Vault()
            println(v.read())
        }
        """
        try await assertEqualAsync(try await run(validSource), "6\n")

        // Mutually exclusive modifiers rejected
        XCTAssertThrowsError(try parseLila(source: "object A { isolated private var x: Int := 0 }"))
        XCTAssertThrowsError(try parseLila(source: "object A { public isolated var x: Int := 0 }"))
        // Invalid placements of `isolated`
        XCTAssertThrowsError(try parseLila(source: "object A { isolated func f() {} }"))
        XCTAssertThrowsError(try parseLila(source: "object A { isolated func init() {} }"))
        XCTAssertThrowsError(try parseLila(source: "object A { isolated operator +(a: Self, b: Self) -> Self { return a } }"))
        XCTAssertThrowsError(try parseLila(source: "object A { isolated type Item = Int }"))
        XCTAssertThrowsError(try parseLila(source: "struct S { isolated x: Int }"))
        XCTAssertThrowsError(try parseLila(source: "isolated let g: Int := 1"))
        XCTAssertThrowsError(try parseLila(source: "func main() { isolated var x: Int := 1 }"))
        XCTAssertThrowsError(try parseLila(source: "typespec T = object { isolated var x: Int }"))
    }

    func testMultiplePtrRejectedInIsolatedFieldsRecursively() async throws {
        // Default visibility is isolated, so bare `multiple ptr` produces targeted diagnostic
        let defaultIsoMultiple = """
        struct Node { v: Int }
        object Holder {
            var next: multiple ptr Node
        }
        func main() {}
        """
        await assertIsolationError(defaultIsoMultiple, containing: "Declare this field 'private' or 'public'")

        // Explicit isolated multiple mut ptr
        let explicitIsoMultiple = """
        struct Node { v: Int }
        object Holder {
            isolated var next: multiple mut ptr Node
        }
        func main() {}
        """
        await assertIsolationError(explicitIsoMultiple, containing: "multiple ptr")

        // Hidden inside struct
        let viaStruct = """
        struct Node { v: Int }
        struct Wrap { p: multiple ptr Node }
        object Holder {
            isolated var w: Wrap
        }
        func main() {}
        """
        await assertIsolationError(viaStruct, containing: "multiple ptr")

        // Hidden inside single ptr -> struct -> multiple ptr
        let viaSinglePtr = """
        struct Node { v: Int }
        struct Wrap { p: multiple ptr Node }
        object Holder {
            isolated var w: single mut ptr Wrap
        }
        func main() {}
        """
        await assertIsolationError(viaSinglePtr, containing: "multiple ptr")

        // Hidden inside nested object's private field
        let viaNestedObjectPrivate = """
        struct Node { v: Int }
        object Inner {
            private var p: multiple ptr Node
        }
        object Outer {
            isolated var inner: Inner
        }
        func main() {}
        """
        await assertIsolationError(viaNestedObjectPrivate, containing: "multiple ptr")

        // Hidden inside union variant
        let viaUnion = """
        struct Node { v: Int }
        union Link = | None | Some(p: multiple ptr Node)
        object Holder {
            isolated var link: Link
        }
        func main() {}
        """
        await assertIsolationError(viaUnion, containing: "multiple ptr")

        // Hidden inside Array<multiple ptr Node>
        let viaArray = """
        import Collections.Array
        struct Node { v: Int }
        object Holder {
            isolated var nodes: Array<multiple ptr Node>
        }
        func main() {}
        """
        await assertIsolationError(viaArray, containing: "multiple ptr")

        // Hidden inside newtype and alias
        let viaNewtypeAlias = """
        struct Node { v: Int }
        newtype WrappedPtr = multiple ptr Node
        alias NodePtr = WrappedPtr
        object Holder {
            isolated var w: NodePtr
        }
        func main() {}
        """
        await assertIsolationError(viaNewtypeAlias, containing: "multiple ptr")

        // Allowed when declared private or public
        let allowedPrivate = """
        struct Node { v: Int }
        object Holder {
            private var next: multiple ptr Node
            public func get() -> Int { return self.next.v }
        }
        func main() {
            let p: multiple ptr Node := Node(v: 42)
            let h := Holder(next: p)
            println(h.get())
        }
        """
        await assertEqualAsync(try? await run(allowedPrivate), "42\n")
    }

    func testAutoGeneratedConstructorOwnershipTransfer() async throws {
        // Fresh allocation and `takes` both work in auto-generated constructor
        let validAutoInit = """
        struct Data { v: Int }
        struct Pair { p: single mut ptr Data }
        object Worker {
            isolated var buf: single mut ptr Data
            isolated var pair: Pair
            public func sum() -> Int {
                return self.buf.v + self.pair.p.v
            }
        }
        func main() {
            var d: single mut ptr Data := Data(v: 10)
            let w := Worker(buf: takes d, pair: Pair(p: Data(v: 32)))
            println(w.sum())
        }
        """
        try await assertEqualAsync(try await run(validAutoInit), "42\n")

        // Passing existing single ptr without `takes` fails LP002
        let missingTakes = """
        struct Data { v: Int }
        object Worker {
            isolated var buf: single mut ptr Data
        }
        func main() {
            var d: single mut ptr Data := Data(v: 10)
            let w := Worker(buf: d)
        }
        """
        await assertPointerError(missingTakes, code: .LP002)

        // Passing existing non-copyable composite fails LP011
        let copyNonCopyableComposite = """
        struct Data { v: Int }
        struct Pair { p: single mut ptr Data }
        object Worker {
            isolated var pair: Pair
        }
        func main() {
            let p := Pair(p: Data(v: 1))
            let w := Worker(pair: p)
        }
        """
        await assertPointerError(copyNonCopyableComposite, code: .LP011)
    }

    func testOperatorCannotAccessIsolatedFieldsOrNonCopyableOperands() async throws {
        let operatorIsolatedField = """
        object Vec {
            var x: Int
            public operator +(a: Self, b: Self) -> Self {
                return Vec(x: a.x + b.x)
            }
        }
        func main() {
            let v := Vec(x: 1) + Vec(x: 2)
        }
        """
        await assertIsolationError(operatorIsolatedField, containing: "not on parameter 'a'")

        let operatorNonCopyable = """
        struct Data { v: Int }
        object Box {
            isolated var p: single mut ptr Data
            public func get() -> Int { return self.p.v }
            public operator +(a: Self, b: Self) -> Int {
                return a.get() + b.get()
            }
        }
        func main() {
            let a := Box(p: Data(v: 1))
            let b := Box(p: Data(v: 2))
            println(a + b)
        }
        """
        await assertPointerError(operatorNonCopyable, code: .LP011)
    }

    // MARK: - Section 3: Per-Instance Boundary, Acquisition, Multiple Ptr, Equality

    func testPerInstanceLiteralSelfRule() async throws {
        // Direct access on another instance parameter rejected
        let otherParam = """
        object Counter {
            isolated var count: Int := 0
            public mutating func merge(other: Counter) {
                self.count := self.count + other.count
            }
        }
        func main() {}
        """
        await assertIsolationError(otherParam, containing: "only be accessed on 'self'")

        // Chained access on self.next.count rejected
        let chainedSelf = """
        object Counter {
            isolated var count: Int := 0
            private var next: multiple ptr Counter
            public mutating func mergeNext() {
                self.count := self.count + self.next.count
            }
        }
        func main() {}
        """
        await assertIsolationError(chainedSelf, containing: "only be accessed on 'self'")

        // Interacting with another instance via method is allowed
        let viaMethod = """
        object Counter {
            isolated var count: Int := 0
            public func getValue() -> Int { return self.count }
            public mutating func merge(other: Counter) {
                self.count := self.count + other.getValue()
            }
        }
        func main() {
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

            public func init(takes buf: single mut ptr Buffer) {
                self.buf := takes buf
            }

            public mutating func replace(takes next: single mut ptr Buffer) {
                self.buf := takes next
            }

            public mutating func reset() {
                self.buf := Buffer(size: 99)
            }

            public func size() -> Int {
                return self.buf.size
            }
        }
        func main() {
            var b1: single mut ptr Buffer := Buffer(size: 20)
            var w := Worker(takes b1)
            println(w.size())
            var b2: single mut ptr Buffer := Buffer(size: 30)
            w.replace(takes b2)
            println(w.size())
            w.reset()
            println(w.size())
        }
        """
        try await assertEqualAsync(try await run(source), "20\n30\n99\n")
    }

    func testObjectsBehindMultiplePtrResourceBoundary() async throws {
        // Object with single ptr cannot be behind multiple ptr (LP013)
        let nonCopyableBehindMultiple = """
        struct Data { v: Int }
        object Holder {
            isolated var d: single mut ptr Data
        }
        func main() {
            let p: multiple ptr Holder := Holder(d: Data(v: 1))
        }
        """
        await assertPointerError(nonCopyableBehindMultiple, code: .LP013)

        // Copyable object with isolated primitive field CAN be behind multiple ptr
        let copyableBehindMultiple = """
        object Counter {
            isolated var n: Int := 5
            public func get() -> Int { return self.n }
        }
        func main() {
            let p: multiple ptr Counter := Counter()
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
        func main() {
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
            public func leak() -> single mut ptr Data {
                return self.data
            }
        }
        func main() {}
        """
        await assertIsolationError(returnPtr, containing: "cannot be returned")

        // Moving out of isolated field via takes -> LP010
        let takesField = """
        struct Data { v: Int }
        func consume(takes p: single mut ptr Data) {}
        object Holder {
            isolated var data: single mut ptr Data
            public mutating func steal() {
                consume(takes self.data)
            }
        }
        func main() {}
        """
        await assertPointerError(takesField, code: .LP010)

        // Assigning isolated single ptr to a public/private field of self
        let assignToPublicField = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            public var leaked: single mut ptr Data
            public mutating func escape() {
                self.leaked := self.data
            }
        }
        func main() {}
        """
        await assertIsolationError(assignToPublicField, containing: "cannot be stored in field")

        // Storing isolated single ptr in global variable
        let assignToGlobal = """
        struct Data { v: Int }
        var globalData: single mut ptr Data := Data(v: 0)
        @sideEffects(State)
        object Holder {
            isolated var data: single mut ptr Data
            public func leak() {
                globalData := self.data
            }
        }
        func main() {}
        """
        await assertIsolationError(assignToGlobal, containing: "global variable")

        // Capturing local pointer in nested func
        let nestedFuncCapture = """
        struct Data { v: Int }
        func useLocal(d: local ptr Data) -> Int {
            func inner() -> Int {
                return d.v
            }
            return inner()
        }
        func main() {}
        """
        await assertPointerError(nestedFuncCapture, code: .LP005)
    }

    func testScopedLocalAccessAndReadOnlyDowngrade() async throws {
        let validLocalBorrows = """
        struct Data { v: Int }
        func readVal(d: local ptr Data) -> Int { return d.v }
        func bumpVal(d: local mut ptr Data) { d.v := d.v + 1 }
        func readAlias(a: local multiple ptr Data, b: local multiple ptr Data) -> Int {
            let a2 := a
            return a2.v + b.v
        }
        object Holder {
            isolated var data: single mut ptr Data
            isolated var count: Int := 10

            public func inspect() -> Int {
                return readVal(self.data) + readAlias(self.data, self.data)
            }

            public mutating func increment() {
                bumpVal(mut self.data)
            }
        }
        func main() {
            var h := Holder(data: Data(v: 5))
            println(h.inspect())
            h.increment()
            println(h.inspect())
        }
        """
        try await assertEqualAsync(try await run(validLocalBorrows), "15\n18\n")

        // Non-mutating method cannot lend `isolated var data: single mut ptr Data` as `local mut ptr`
        let readOnlyMethodMutBorrow = """
        struct Data { v: Int }
        func bumpVal(d: local mut ptr Data) { d.v := d.v + 1 }
        object Holder {
            isolated var data: single mut ptr Data
            public func illegalBump() {
                bumpVal(mut self.data)
            }
        }
        func main() {}
        """
        await assertPointerError(readOnlyMethodMutBorrow, code: .LP004)

        // Non-mutating method cannot directly mutate through isolated single mut ptr field
        let readOnlyMethodDirectWrite = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            public func illegalWrite() {
                self.data.v := 99
            }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(readOnlyMethodDirectWrite)) { error in
            XCTAssertEqual(error as? LilaCompileError, .mutatingInNonMutatingMethod(member: "v"))
        }
    }

    func testReceiverAwareExclusivityLP007() async throws {
        // Mutating method receiver overlaps `self.data`
        let mutatingMethodOverlap = """
        struct Data { v: Int }
        object Holder {
            isolated var data: single mut ptr Data
            mutating func modify(d: local ptr Data) {
                self.data.v := d.v + 1
            }
            public mutating func trigger() {
                self.modify(self.data)
            }
        }
        func main() {}
        """
        await assertPointerError(mutatingMethodOverlap, code: .LP007)

        // `clobber(mut self, self.data)` overlaps
        let selfAndFieldOverlap = """
        struct Data { v: Int }
        func clobber(h: local mut ptr Holder, d: local ptr Data) {}
        object Holder {
            isolated var data: single mut ptr Data
            public mutating func trigger() {
                clobber(mut self, self.data)
            }
        }
        func main() {}
        """
        await assertPointerError(selfAndFieldOverlap, code: .LP007)
    }

    // MARK: - Section 6 & 8: Transitive Path Isolation, Containers, `self`, `newtype`, `match`

    func testTransitivePathIsolationThroughPublicNestedField() async throws {
        let validNested = """
        struct Employee { id: Int }
        object Department {
            public var lead: single mut ptr Employee
        }
        func viewEmp(e: local ptr Employee) -> Int { return e.id }
        object Company {
            isolated var eng: Department
            public func leadId() -> Int {
                return viewEmp(self.eng.lead)
            }
        }
        func main() {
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
            public func leak() -> single mut ptr Employee {
                return self.eng.lead
            }
        }
        func main() {}
        """
        await assertIsolationError(leakNested, containing: "self.eng.lead")
    }

    func testBuffersAndMatchNonCopyableChecks() async throws {
        // Array<Int> in isolated field works (Rule 0)
        let isolatedIntArray = """
        import Collections.Array
        object Bag {
            isolated var items: Array<Int>
            public func sum() -> Int {
                var total := 0
                for x in self.items {
                    total := total + x
                }
                return total
            }
        }
        func main() {
            let b := Bag(items: [10, 20, 12])
            println(b.sum())
        }
        """
        try await assertEqualAsync(try await run(isolatedIntArray), "42\n")

        // Array<single ptr Data> rejected at monomorphization (__bufGet LP002)
        let arrayOfSinglePtr = """
        import Collections.Array
        struct Data { v: Int }
        func main() {
            var a: Array<single mut ptr Data> := [Data(v: 1)]
        }
        """
        await assertPointerError(arrayOfSinglePtr, code: .LP002)

        // match on isolated non-copyable union rejected
        let matchIsolatedUnion = """
        struct Data { v: Int }
        union OptData = | None | Some(p: single mut ptr Data)
        object Holder {
            isolated var opt: OptData
            public func read() -> Int {
                match self.opt {
                    None => { return 0 }
                    Some(p) => { return p.v }
                }
            }
        }
        func main() {}
        """
        await assertIsolationError(matchIsolatedUnion, containing: "cannot match by value")
    }

    func testNewtypeCannotStripIsolation() async throws {
        let wrapIsolated = """
        struct Data { v: Int }
        newtype SecretData = single mut ptr Data
        object Holder {
            isolated var data: single mut ptr Data
            public func wrap() -> SecretData {
                return SecretData(self.data)
            }
        }
        func main() {}
        """
        await assertIsolationError(wrapIsolated, containing: "cannot be wrapped in newtype")
    }

    func testSelfCopyableVsNonCopyable() async throws {
        // Copyable object can return `self`
        let copyableSelf = """
        object Counter {
            isolated var n: Int := 0
            public func clone() -> Counter {
                return self
            }
            public func get() -> Int { return self.n }
        }
        func main() {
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
            public func clone() -> Holder {
                return self
            }
        }
        func main() {}
        """
        await assertIsolationError(nonCopyableSelf, containing: "cannot be returned")
    }

    // MARK: - Section 9 & 10: Generics & Factory Return Values

    func testGenericObjectWithIsolatedFieldTwoPassCheck() async throws {
        // Box<Int> succeeds
        let boxInt = """
        object Box<T> {
            var value: T
            public func get() -> T {
                return self.value
            }
        }
        func main() {
            let b := Box<Int>(value: 42)
            println(b.get())
        }
        """
        try await assertEqualAsync(try await run(boxInt), "42\n")

        // Box<multiple ptr Data> rejected at monomorphization
        let boxMultiplePtr = """
        struct Data { v: Int }
        object Box<T> {
            var value: T
        }
        func main() {
            let p: multiple ptr Data := Data(v: 1)
            let b := Box<multiple ptr Data>(value: p)
        }
        """
        await assertIsolationError(boxMultiplePtr, containing: "multiple ptr")

        // Box<single mut ptr Data> rejected when get() attempts to return isolated single ptr
        let boxSinglePtr = """
        struct Data { v: Int }
        object Box<T> {
            var value: T
            public func get() -> T {
                return self.value
            }
        }
        func main() {
            let b := Box<single mut ptr Data>(value: Data(v: 1))
        }
        """
        await assertIsolationError(boxSinglePtr, containing: "cannot be returned")
    }

    func testGenericFunctionWithLocalPtrAndFactoryReturnValues() async throws {
        let source = """
        struct Data { v: Int }
        func readGeneric<T>(x: local ptr T) -> Bool {
            return true
        }
        func cloneData(src: local ptr Data) -> single mut ptr Data {
            return Data(v: src.v * 2)
        }
        object Factory {
            public func make(v: Int) -> single mut ptr Data {
                return Data(v: v)
            }
        }
        object Worker {
            isolated var data: single mut ptr Data
            isolated var factory: Factory

            private func makeOwn() -> single mut ptr Data {
                return Data(v: 100)
            }

            public mutating func rebuild() -> Bool {
                let ok := readGeneric(self.data)
                self.data := cloneData(self.data)
                let doubled := self.data.v
                self.data := self.factory.make(doubled + 1)
                return ok
            }

            public mutating func reset() {
                self.data := self.makeOwn()
            }

            public func get() -> Int { return self.data.v }
        }
        func main() {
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
            public func init(flag: Bool) {
                if flag {
                    self.x := 10
                } else {
                    self.x := 20
                }
            }
            public func get() -> Int { return self.x }
        }
        func main() {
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
            public func init(flag: Bool) {
                if flag {
                    self.x := 10
                }
            }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(oneBranchOnly)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Pair", field: "x"))
        }

        // Reading self.x before initialization -> compile error
        let readBeforeInit = """
        object Pair {
            isolated var x: Int
            public func init() {
                let y := self.x
                self.x := y
            }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(readBeforeInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Pair", field: "x"))
        }

        // Borrowing self.x before initialization -> compile error
        let borrowBeforeInit = """
        func peek(v: local ptr Int) {}
        object Pair {
            isolated var x: Int
            public func init() {
                peek(self.x)
                self.x := 1
            }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(borrowBeforeInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Pair", field: "x"))
        }

        // Assigning `let` field inside a loop in `init` -> compile error
        let letInLoop = """
        object Pair {
            isolated let x: Int
            public func init() {
                for i in 1..2 {
                    self.x := i
                }
                self.x := 3
            }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(letInLoop)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Pair", field: "x"))
        }
    }

    func testStructDeinitNonLeakAndRuntimeCleanupTraversal() async throws {
        // struct deinit cannot move out of field via takes -> LP010
        let deinitLeak = """
        struct Data { v: Int }
        var escaped: single mut ptr Data := Data(v: 0)
        struct Guard {
            p: single mut ptr Data
            deinit {
                escaped := takes p
            }
        }
        func main() {}
        """
        await assertPointerError(deinitLeak, code: .LP010)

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
        func main() {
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
            if !of.get(0).isIsolated() || of.get(0).isPublic() {
                compileError("implicitIso flags mismatch")
            }
            if !of.get(1).isIsolated() || of.get(1).isPublic() {
                compileError("explicitIso flags mismatch")
            }
            if of.get(2).isIsolated() || of.get(2).isPublic() {
                compileError("priv flags mismatch")
            }
            if of.get(3).isIsolated() || !of.get(3).isPublic() {
                compileError("pub flags mismatch")
            }
        }
        func main() {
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
        @sideEffects(IO.Console)
        object Box {
            isolated let first: Tag
            isolated var second: mut ptr Tag
            deinit {
                println(self.first.id * 10 + self.second.id)
            }
        }
        func main() {
            if true {
                let b: ptr Box := Box(first: Tag(id: 1), second: Tag(id: 2))
                println(0)
            }
            println(99)
        }
        """
        try await assertEqualAsync(try await run(objectDeinitOrder), "0\n12\n2\n1\n99\n")

        // `self` escape inside init or object deinit -> LP005 (even when holding isolated fields)
        let selfEscapeInit = """
        struct Data { v: Int }
        func takeObj(takes g: single mut ptr Guard) {}
        object Guard {
            isolated var d: mut ptr Data
            public func init(takes d: ptr Data) {
                self.d := Data(v: 1)
                takeObj(takes self)
            }
        }
        func main() {}
        """
        await assertPointerError(selfEscapeInit, code: .LP005)

        let selfEscapeDeinit = """
        struct Data { v: Int }
        var leaked: single mut ptr Guard := Guard()
        object Guard {
            isolated var d: mut ptr Data
            public func init() { self.d := Data(v: 1) }
            deinit {
                let leak: single mut ptr Guard := self
            }
        }
        func main() {}
        """
        await assertPointerError(selfEscapeDeinit, code: .LP005)

        // `takes self.iso` in object deinit -> LP010
        let takesFieldInObjDeinit = """
        struct Data { v: Int }
        func consume(takes d: single mut ptr Data) {}
        object Guard {
            isolated var d: mut ptr Data
            deinit {
                consume(takes self.d)
            }
        }
        func main() {}
        """
        await assertPointerError(takesFieldInObjDeinit, code: .LP010)

        // Short-form `ptr` / `mut ptr` on isolated field + temporary passed without marker to init(takes ...)
        let shortFormAndTempInit = """
        struct Data { v: Int }
        object Worker {
            isolated var data: mut ptr Data
            public func init(takes data: mut ptr Data) {
                self.data := takes data
            }
            public func value() -> Int { return self.data.v }
        }
        func main() {
            let w := Worker(Data(v: 55))
            println(w.value())
        }
        """
        try await assertEqualAsync(try await run(shortFormAndTempInit), "55\n")

        // Freeze copyable object with isolated primitive field -> allowed; non-copyable / deinit -> LP013
        let freezeCopyableIsolated = """
        object Counter {
            isolated var n: Int := 7
            public func get() -> Int { return self.n }
        }
        func main() {
            var s: single mut ptr Counter := Counter()
            var m: multiple ptr Counter := takes s
            println(m.get())
        }
        """
        try await assertEqualAsync(try await run(freezeCopyableIsolated), "7\n")

        let freezeDeinitObject = """
        object Guard {
            isolated let id: Int
            deinit {}
        }
        func main() {
            var g: single mut ptr Guard := Guard(id: 1)
            var m: multiple ptr Guard := takes g
        }
        """
        await assertPointerError(freezeDeinitObject, code: .LP013)

        let freezeIsolatedPtrObject = """
        struct Data { v: Int }
        object Holder {
            isolated var d: single mut ptr Data
        }
        func main() {
            var h: single mut ptr Holder := Holder(d: Data(v: 1))
            var m: multiple ptr Holder := takes h
        }
        """
        await assertPointerError(freezeIsolatedPtrObject, code: .LP013)

        // `var a := d` on `local multiple ptr` aliasing isolated borrow works read-only and cannot escape
        let varLocalMultipleAlias = """
        struct Data { v: Int }
        func readTwo(d: local multiple ptr Data) -> Int {
            var a := d
            var b := d
            return a.v + b.v
        }
        object Holder {
            isolated var d: mut ptr Data
            public func total() -> Int {
                return readTwo(self.d)
            }
        }
        func main() {
            let h := Holder(d: Data(v: 21))
            println(h.total())
        }
        """
        try await assertEqualAsync(try await run(varLocalMultipleAlias), "42\n")

        let varLocalMultipleEscape = """
        struct Data { v: Int }
        func badHelper(d: local multiple ptr Data) -> multiple ptr Data {
            var a := d
            return a
        }
        object Holder {
            isolated var d: mut ptr Data
            public func leak() -> multiple ptr Data {
                return badHelper(self.d)
            }
        }
        func main() {}
        """
        await assertPointerError(varLocalMultipleEscape, code: .LP005)

        // `for x in self.items` on isolated `single mut ptr Array<Int>` works read-only; mutation inside loop -> LP007
        let forOverIsolatedPtrOk = """
        import Collections.Array
        object Bag {
            isolated var items: mut ptr Array<Int>
            public func sum() -> Int {
                var total := 0
                for x in self.items {
                    total := total + x
                }
                return total
            }
        }
        func main() {
            let b := Bag(items: [10, 20, 12])
            println(b.sum())
        }
        """
        try await assertEqualAsync(try await run(forOverIsolatedPtrOk), "42\n")

        let forOverIsolatedPtrMutate = """
        import Collections.Array
        func bumpArr(a: local mut ptr Array<Int>) { a.add(9) }
        object Bag {
            isolated var items: mut ptr Array<Int>
            public mutating func bad() {
                for x in self.items {
                    bumpArr(mut self.items)
                }
            }
        }
        func main() {}
        """
        await assertPointerError(forOverIsolatedPtrMutate, code: .LP007)
    }
}
