import XCTest
@testable import LilaCompiler

final class LilaPointerModelV2Tests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func runWithWarnings(_ source: String) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureOutputWithWarnings(source: source)
    }

    private func assertCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected compile error, but succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            if let substring {
                XCTAssertTrue(
                    err.description.contains(substring),
                    "Expected '\(err.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertSyntaxOrCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected syntax or compile error, but succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            if let substring {
                XCTAssertTrue(err.description.contains(substring), "Expected '\(err.description)' to contain '\(substring)'", file: file, line: line)
            }
        } catch let err as LilaParseError {
            if let substring {
                XCTAssertTrue(err.message.contains(substring), "Expected '\(err.message)' to contain '\(substring)'", file: file, line: line)
            }
        } catch let err as LilaSyntaxError {
            if let substring {
                XCTAssertTrue(err.message.contains(substring), "Expected '\(err.message)' to contain '\(substring)'", file: file, line: line)
            }
        } catch {
            XCTFail("Expected compile/parse/syntax error, got \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. Pointer Grammar & Keyword Disambiguation

    func testUnifiedPointerGrammarAndContextualKeywordDisambiguation() async throws {
        // Contextual keywords valid as identifiers; disambiguation for take(), take:, for view in, view (...) vs ->
        let validDisambiguation = """
        struct Box {
            val: Int
            take: Int
        }

        fn take(x: Int) -> Int = x + 1

        object CounterHelper {
            public let base: Int
            public fn take(n: Int) -> Int = self.base + n
        }

        fn applyViewPtr(p: view (single const ptr Box)) -> Int = p.val
        fn applyViewFn(x: Int, f: view (Int) -> Int) -> Int = f(x)

        fn main() {
            let takeVal := take(40)
            let helper := CounterHelper(base: 10)
            let view := 1
            let sync := true
            let const := 2

            let views: Array<Int> := [3, 4]
            var sum := 0
            for view in views {
                sum := sum + view
            }

            let boxed: single const ptr Box := Box(val: 5, take: 9)
            let derefView := applyViewPtr(boxed)
            let fnRes := applyViewFn(6, fn (n) = n * 2)

            if sync {
                println(takeVal + helper.take(const) + view + sum + derefView + fnRes)
            }
        }
        """
        // 41 + 12 + 1 + 7 + 5 + 12 = 78
        try await assertEqualAsync(try await run(validDisambiguation), "78\n")

        // Omitted modifiers, multiple mut ptr, and local ... ptr forms rejected everywhere
        let invalidTypes = [
            "struct D { x: Int }\nfn f(p: ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: mut ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: const ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: single ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: multiple ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: sync ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: multiple mut ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: local ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: local mut ptr D) {}\nfn main() {}",
            "struct D { x: Int }\nfn f(p: local multiple ptr D) {}\nfn main() {}",
            "fn f(cb: local ptr (Int) -> Int) {}\nfn main() {}",
            "fn main() { let a := [1, 2]\nfor local x in a { println(x) } }",
        ]
        for bad in invalidTypes {
            await assertSyntaxOrCompileError(bad)
        }

        // Contextual keywords forbidden as user-defined type names; reserved keywords forbidden everywhere
        for badDecl in [
            "struct view { x: Int }\nfn main() {}",
            "struct take { x: Int }\nfn main() {}",
            "object sync { var x: Int := 0 }\nfn main() {}",
            "alias const = Int\nfn main() {}",
            "fn main() { let mut := 1 }",
            "fn main() { let single := 1 }",
            "fn main() { let multiple := 1 }",
            "fn main() { let ptr := 1 }",
        ] {
            await assertSyntaxOrCompileError(badDecl)
        }
    }

    // MARK: - 2. NoDeinit, Frozen, multiple const ptr Family DAG, & Reflection

    func testNoDeinitFrozenSingleInsideMultipleAndReflection() async throws {
        // Parametric Frozen => Escapable & Copyable & NoDeinit, reflection predicates, ReflectPointerAccess enum, and Family DAG
        let source = """
        struct InnerRes {
            id: Int
            deinit { println(id) }
        }

        struct Dad { age: Int }
        struct Mum { name: String }
        struct Family {
            dad: multiple const ptr Dad
            mum: multiple const ptr Mum
        }

        @sideEffects(Contained)
        synchronized object MonitorCounter {
            isolated var count: Int := 0
            public mutating fn inc() { self.count := self.count + 1 }
            public fn get() -> Int = self.count
        }

        isolated object IsoRegion { var x: Int := 0 }

        fn acceptNoDeinit<T: NoDeinit>(x: view T) -> Bool = true

        fn shareFrozen<T: Frozen>(take p: single const ptr T) -> multiple const ptr T {
            return take p
        }

        comptime fn inspectAccess<local? T>() -> String {
            match reflect.pointerAccess(T) {
                ReflectPointerAccess.Single => { return "Single" }
                ReflectPointerAccess.Multiple => { return "Multiple" }
                ReflectPointerAccess.Sync => { return "Sync" }
                ReflectPointerAccess.Isolated => { return "Isolated" }
                ReflectPointerAccess.Local => { return "Local" }
                ReflectPointerAccess.NotAPointer => { return "NotAPointer" }
            }
        }

        comptime fn buildAccessSummary() -> String {
            let a := inspectAccess<single const ptr Dad>()
            let b := inspectAccess<multiple const ptr Family>()
            let c := inspectAccess<sync mut ptr MonitorCounter>()
            let d := inspectAccess<view Dad>()
            let e := inspectAccess<Int>()
            let f := inspectAccess<IsoRegion>()
            return a ++ "," ++ b ++ "," ++ c ++ "," ++ d ++ "," ++ e ++ "," ++ f
        }

        fn main() {
            comptime {
                assert(reflect.hasDeinit(Int) == false, "Int hasDeinit")
                assert(reflect.hasDeinit(InnerRes) == true, "InnerRes hasDeinit")
                assert(reflect.hasDeinit(single mut ptr Int) == false, "single mut ptr Int hasDeinit")
                assert(reflect.hasDeinit(single const ptr InnerRes) == true, "single const ptr InnerRes hasDeinit")
                assert(reflect.hasDeinit(sync mut ptr MonitorCounter) == false, "sync hasDeinit")

                assert(reflect.isFrozen(Int) == true, "Int isFrozen")
                assert(reflect.isFrozen(Dad) == true, "Dad isFrozen")
                assert(reflect.isFrozen(Family) == true, "Family (with multiple const ptr) isFrozen")
                assert(reflect.isFrozen(multiple const ptr Dad) == true, "multiple const ptr Dad isFrozen")
                assert(reflect.isFrozen(single const ptr Dad) == false, "single const ptr Dad is not Frozen")
                assert(reflect.isCopyable(single const ptr Dad) == false, "single const ptr Dad is not Copyable")
                assert(reflect.isEscapable(single const ptr Dad) == true, "single const ptr Dad is Escapable")
                assert(reflect.isNoDeinit(single const ptr Dad) == true, "single const ptr Dad is NoDeinit")
                assert(reflect.isFrozen(single mut ptr Dad) == false, "single mut ptr Dad isFrozen")
                assert(reflect.isFrozen(sync mut ptr MonitorCounter) == false, "sync isFrozen")
                assert(reflect.isFrozen(InnerRes) == false, "InnerRes isFrozen")
                assert(reflect.isFrozen(@sideEffects(Pure) (Int) -> Int) == false, "erased pure fn is not Frozen")
                assert(reflect.isFrozen(single const ptr @sideEffects(Pure) () -> Int) == false, "owned closure ptr not Frozen")
                assert(reflect.isFrozen(view () -> Int) == false, "view closure not Frozen")
            }

            let accStr := comptime buildAccessSummary()
            println(accStr)

            var bert: single mut ptr Dad := Dad(age: 40)
            var anna: single mut ptr Mum := Mum(name: "Anna")
            let frozenBert: multiple const ptr Dad := take bert
            let frozenAnna: multiple const ptr Mum := take anna
            let family: single const ptr Family := Family(dad: frozenBert, mum: frozenAnna)
            let shared: multiple const ptr Family := shareFrozen(take family)
            let aliasShared := shared
            println(shared.dad.age)
            println(aliasShared.mum.name)

            let mutIntPtr: single mut ptr Int := 77
            println(acceptNoDeinit(mutIntPtr))
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "Single,Multiple,Sync,Local,NotAPointer,NotAPointer\n40\nAnna\ntrue\n"
        )

        // Cannot redefine or explicitly implement built-in NoDeinit / Frozen
        await assertCompileError("typespec Frozen = object { fn x() -> Int }\nfn main() {}")
        await assertCompileError("struct S implements Frozen { x: Int }\nfn main() {}")
        await assertCompileError("struct S implements NoDeinit { x: Int }\nfn main() {}")

        // Synchronized object field requires NoDeinit
        await assertCompileError("""
        struct Res {
            x: Int
            deinit {}
        }
        @sideEffects(Contained)
        synchronized object BadSync {
            isolated var slot: Optional<single mut ptr Res> := None
        }
        fn main() {}
        """, containing: "NoDeinit")

        // multiple const ptr requires Frozen; single const ptr is not Frozen
        await assertCompileError("""
        struct Box { x: Int }
        struct BadWrap { p: single mut ptr Box }
        fn main() {
            let p: multiple const ptr BadWrap := BadWrap(p: Box(x: 1))
        }
        """, containing: "multiple const ptr")

        await assertCompileError("""
        struct Dad { age: Int }
        struct Family { dad: single const ptr Dad }
        fn main() {
            let f: multiple const ptr Family := Family(dad: Dad(age: 40))
        }
        """, containing: "single const ptr")
    }

    // MARK: - 3. Synchronized Objects, sync mut ptr Containers, Gating & By-Value Passing

    func testSyncMutPtrRulesContainersGatingAndByValuePassing() async throws {
        let validSync = """
        @sideEffects(Contained)
        synchronized object Counter {
            isolated var value: Int := 0
            public fn init(start: Int) { self.value := start }
            public mutating fn increment() { self.value := self.value + 1 }
            public fn get() -> Int = self.value
        }

        fn getFirst(a: Array<sync mut ptr Counter>) -> sync mut ptr Counter = a[0]

        fn bumpAllByCopy(counters: Array<sync mut ptr Counter>) -> Array<sync mut ptr Counter> {
            for c in counters {
                c.increment()
            }
            return counters
        }

        fn main() {
            let c1: sync mut ptr Counter := Counter(10)
            let c2: sync mut ptr Counter := Counter(20)
            var arr: Array<sync mut ptr Counter> := [c1, c2]
            arr[0].increment()
            getFirst(arr).increment()
            let updated := bumpAllByCopy(arr)
            println(c1.get())
            println(c2.get())
            println(updated.count())

            // single mut ptr Array<sync mut ptr Counter> allowed & auto-derefs non-borrow APIs
            let ownedArr: single mut ptr Array<sync mut ptr Counter> := [c1, c2]
            println(ownedArr.count())
        }
        """
        // c1 starts 10 -> arr[0].increment (11) -> getFirst(arr).increment (12) -> bumpAllByCopy (13); c2 = 21
        try await assertEqualAsync(try await run(validSync), "13\n21\n2\n2\n")

        // Bare synchronized object, wrong pointee on sync mut ptr, and user composites containing sync mut ptr rejected
        for badSync in [
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn f(c: C) {}\nfn main() {}",
            "struct S { v: Int }\nfn f(p: sync mut ptr S) {}\nfn main() {}",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nstruct Wrap { c: sync mut ptr C }\nfn main() {}",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nstruct Box<T> { item: T }\nfn main() { let _ := Box<sync mut ptr C>(item: C()) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let _: single const ptr Array<sync mut ptr C> := [C()] }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let _: multiple const ptr Array<sync mut ptr C> := [C()] }",
        ] {
            await assertCompileError(badSync)
        }

        // Generic Box<sync mut ptr C> diagnostic names concrete instantiation
        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        struct Box<T> { item: T }
        fn main() {
            let _ := Box<sync mut ptr Counter>(item: Counter())
        }
        """, containing: "Box<sync mut ptr Counter>")

        // == / != and borrow-returning APIs gated on Array<sync mut ptr Counter>
        for gated in [
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let a := C()\nlet b := C()\nprintln(a == b) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let a := [C()]\nlet b := [C()]\nprintln(a == b) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let a := [C()]\nlet _ := a.at(0) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { var a := [C()]\nlet _ := a.atMut(0) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let a := [C()]\nlet _ := a.asSlice() }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { var a := [C()]\nlet _ := a.splitAtMut(1) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let a := [C()]\nfor view x in a {} }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn f<T>(x: view T) {}\nfn main() { f(C()) }",
            "@sideEffects(Contained) synchronized object C { isolated var v: Int := 0 }\nfn main() { let _: view (single mut ptr Array<sync mut ptr C>) := [C()] }",
        ] {
            await assertCompileError(gated)
        }
    }

    // MARK: - 4. Deep Immutability, Local view/mut Aliases & Borrow Locks, No Value Moves

    func testDeepImmutabilityLocalAliasesBorrowLocksAndNoValueMoves() async throws {
        // Direct local `let` mut/view aliases and lexical borrow lock release
        let localAliasAndLock = """
        struct Data { value: Int }

        fn main() {
            var x := Data(value: 10)
            {
                let v: view Data := x
                let v2 := v
                println(v.value + v2.value)
            }
            {
                let m: mut Data := mut x
                m.value := 14
            }
            println(x.value)
        }
        """
        try await assertEqualAsync(try await run(localAliasAndLock), "20\n14\n")

        // Exclusive borrow lock rejects direct read/mutation of `x` while `m` is active
        await assertCompileError("""
        struct Data { value: Int }
        fn main() {
            var x := Data(value: 1)
            let m: mut Data := mut x
            println(x.value)
            m.value := 2
        }
        """)

        // Deep immutability: single const ptr / multiple const ptr / view block nested `single mut ptr` mutation
        for deepConstViolation in [
            "struct Inner { v: Int }\nstruct Outer { inner: single mut ptr Inner }\nfn main() { let c: single const ptr Outer := Outer(inner: Inner(v: 1))\nc.inner.v := 2 }",
            "struct Inner { v: Int }\nstruct Outer { inner: single mut ptr Inner }\nfn inspect(o: view Outer) { o.inner.v := 2 }\nfn main() { var o := Outer(inner: Inner(v: 1))\ninspect(o) }",
            "struct Inner { v: Int }\nstruct Outer { inner: single mut ptr Inner }\nfn drop(take p: single mut ptr Inner) {}\nfn f(o: view Outer) { drop(take o.inner) }\nfn main() {}",
        ] {
            await assertCompileError(deepConstViolation)
        }

        // No value moves on ordinary non-copyable value bindings
        await assertCompileError("""
        struct Res { id: Int, deinit { println(id) } }
        fn eat(r: Res) {}
        fn main() {
            var r := Res(id: 1)
            eat(take r)
        }
        """)
    }

    // MARK: - 5. Destructive Optional take, Consuming vs Borrow match, & Freeze/Share

    func testDestructiveOptionalTakeLinkedListPopAndMatchSemantics() async throws {
        // Linked-list pop conformance idiom + deinit cleanup + Optional take self.slot inside deinit
        let linkedListAndDeinit = """
        open std.convert { intToString }

        struct Node {
            val: Int
            next: Optional<single mut ptr Node>
        }

        object Stack {
            var head: Optional<single mut ptr Node> := None

            public mutating fn push(v: Int) {
                var old := take self.head
                self.head := Some(Node(val: v, next: take old))
            }

            public mutating fn pop() -> Optional<single mut ptr Node> {
                match take self.head {
                    Some(n) => {
                        self.head := take n.next
                        return Some(take n)
                    }
                    None => { return None }
                }
            }
        }

        struct OwnedRes {
            id: Int
            deinit { println("drop:" ++ intToString(id)) }
        }

        @sideEffects(IO.Console, Blocking)
        fn releaseRes(take r: single const ptr OwnedRes) {
            println("released:" ++ intToString(r.id))
        }

        @sideEffects(IO.Console, Blocking)
        object SlotHolder {
            var slot: Optional<single const ptr OwnedRes>
            deinit {
                match take self.slot {
                    Some(r) => { releaseRes(take r) }
                    None => {}
                }
            }
        }

        fn main() {
            var st := Stack()
            st.push(10)
            st.push(20)
            match st.pop() {
                Some(n) => { println(n.val) }
                None => { println(-1) }
            }
            match st.pop() {
                Some(n) => { println(n.val) }
                None => { println(-1) }
            }

            // Consuming wildcard match immediately drops extracted item before "after"
            var optSlot: Optional<single mut ptr OwnedRes> := Some(OwnedRes(id: 7))
            match take optSlot {
                Some(_) => { println("wildcard") }
                None => {}
            }
            println("after")

            // Expected-type propagation into Some(take p) freeze conversion via where helper
            var mutNodeSlot: Optional<single mut ptr Node> := Some(Node(val: 99, next: None))
            let frozen := freezeSlot(take mutNodeSlot)
            match frozen {
                Some(n) => { println(n.val) }
                None => { println(0) }
            }

            // Holder deinit runs take self.slot cleanly
            if true {
                let h := SlotHolder(slot: Some(OwnedRes(id: 55)))
            }
        } where {
            fn freezeSlot(take s: Optional<single mut ptr Node>) -> Optional<single const ptr Node> {
                match take s {
                    Some(p) => return Some(take p)
                    None => return None
                }
            }
        }
        """
        let expected = """
        20
        10
        drop:7
        wildcard
        after
        99
        released:55
        drop:55
        """ + "\n"
        try await assertEqualAsync(try await run(linkedListAndDeinit), expected)

        // Optional<T>.take() removed, no implicit Optional covariance, no if guard on consuming non-copyable arm,
        // and hint when using `take` on non-Optional mut (single ptr)
        await assertCompileError("""
        struct D { v: Int }
        fn main() {
            var opt: Optional<single const ptr D> := Some(D(v: 1))
            let _ := opt.take()
        }
        """)

        await assertCompileError("""
        struct D { v: Int }
        fn main() {
            var opt: Optional<single mut ptr D> := Some(D(v: 1))
            let bad: Optional<single const ptr D> := take opt
        }
        """)

        await assertCompileError("""
        struct D { v: Int }
        fn ok(x: Int) -> Bool = x > 0
        fn main() {
            var opt: Optional<single const ptr D> := Some(D(v: 1))
            match take opt {
                Some(p) if ok(p.v) => { println(p.v) }
                _ => {}
            }
        }
        """)

        await assertCompileError("""
        struct Item { v: Int }
        fn bumpAndSteal(slot: mut (single mut ptr Item)) -> single mut ptr Item {
            return take slot
        }
        fn main() {}
        """, containing: "Optional")

        // Read-only borrow `match` read-locks scrutinee against mutation inside arm
        await assertCompileError("""
        struct D { v: Int }
        fn main() {
            var opt: Optional<single mut ptr D> := Some(D(v: 1))
            match opt {
                Some(p) => {
                    let _ := take opt
                    println(p.v)
                }
                None => {}
            }
        }
        """)
    }

    // MARK: - 6. Object-Level where Clauses

    func testObjectLevelWhereClausesAndRules() async throws {
        let validObjectWhere = """
        object Cache<K: Hashable & Equatable, V, comptime MaxEntries: Int> {
            var stats: Metadata := Metadata(hits: 0, misses: 0)

            public fn init() {}

            public mutating fn recordHit() {
                self.stats := bumpHit(self.stats)
            }

            public fn summary() -> Int = self.stats.hits * MaxEntries + scale(1)
        } where {
            struct Metadata {
                hits: Int
                misses: Int
            }

            fn bumpHit(m: Metadata) -> Metadata {
                return Metadata(hits: m.hits + 1, misses: m.misses)
            }

            fn scale(x: Int) -> Int = x * 10
        }

        local object LocalViewBox {
            var n: Int := 0
            public mutating fn bump() { self.n := plusOne(self.n) }
            public fn val() -> Int = self.n
        } where fn plusOne(x: Int) -> Int = x + 1

        @sideEffects(Contained)
        synchronized object SyncWithWhere {
            isolated var v: Int := 2
            public mutating fn step() { self.v := nextVal(self.v) }
            public fn get() -> Int = self.v
        } where {
            fn nextVal(x: Int) -> Int = x * 3
        }

        fn main() {
            var c := Cache<String, Int, 5>()
            c.recordHit()
            c.recordHit()
            println(c.summary())

            var lv := LocalViewBox()
            lv.bump()
            println(lv.val())

            let sw := SyncWithWhere()
            sw.step()
            println(sw.get())
        }
        """
        // 2*5 + 10 = 20; 1; 6
        try await assertEqualAsync(try await run(validObjectWhere), "20\n1\n6\n")

        // Object `where` types forbidden in public/private method signatures, init, operators, assoc types, missing init, and outside the object
        for privacyError in [
            """
            object Box {
                public fn make() -> Helper = Helper(v: 1)
            } where struct Helper { v: Int }
            fn main() {}
            """,
            """
            object Box {
                private fn make() -> Helper = Helper(v: 1)
            } where struct Helper { v: Int }
            fn main() {}
            """,
            """
            object Box {
                var h: Helper := Helper(v: 1)
            } where struct Helper { v: Int }
            fn main() {}
            """,
            """
            object Box { var x: Int := 0 } where struct Helper { v: Int }
            fn main() { let h := Helper(v: 1) }
            """,
        ] {
            await assertCompileError(privacyError)
        }

        // Collision with enclosing object field/method/name rejected; method `where` shadowing emits warning
        await assertCompileError("""
        object Foo {
            var x: Int := 0
        } where fn Foo() -> Int = 1
        fn main() {}
        """)

        let shadowSrc = """
        object Holder {
            public fn compute() -> Int = helper()
            where fn helper() -> Int = 99
        } where fn helper() -> Int = 10

        fn main() {
            let h := Holder()
            println(h.compute())
        }
        """
        let (shadowOut, warnings) = try await runWithWarnings(shadowSrc)
        XCTAssertEqual(shadowOut, "99\n")
        XCTAssertFalse(warnings.isEmpty, "Expected shadowing warning for method where shadowing object where")
    }
}
