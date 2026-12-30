import XCTest
@testable import LilaCompiler

final class LilaCapabilityLatticeTests: LilaTestCase {
    private func compileAndRun(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileFails(
        _ source: String,
        matching predicate: ((LilaCompileError) -> Bool)? = nil,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await compileAndRun(source)
            XCTFail("Expected compile error, but succeeded", file: file, line: line)
        } catch let error as LilaCompileError {
            if let predicate {
                XCTAssertTrue(predicate(error), "Unexpected error case: \(error)", file: file, line: line)
            }
            if let substring {
                XCTAssertTrue(
                    error.description.contains(substring),
                    "Expected error containing '\(substring)', got: \(error.description)",
                    file: file,
                    line: line
                )
            }
        } catch {
            XCTFail("Expected LilaCompileError, got: \(error)", file: file, line: line)
        }
    }

    func testFullCapabilityReflectionMatrixAndSanityChecks() async throws {
        let source = """
        struct WorkItem {
            id: Int
            deinit {}
        }

        local object Guard<local? T> {
            let value: T
            deinit {}
        }

        @effects(Contained)
        synchronized object Counter {
            isolated var count: Int := 0
            public mutating fn inc() { self.count := self.count + 1 }
            public fn get() -> Int = self.count
        }

        isolated object Region {
            isolated var head: Optional<link Node> := None
            public fn init() {}
            public fn checkLink() -> Bool {
                return comptime (
                    reflect.isEscapable(link Node) == true
                    and reflect.isLocal(link Node) == false
                    and reflect.isCopyable(link Node) == true
                    and reflect.isNoDeinit(link Node) == true
                    and reflect.hasDeinit(link Node) == false
                    and reflect.isFrozen(link Node) == false
                )
            }
        } where {
            struct Node { value: Int }
        }

        comptime fn checkCaps<local? T>(
            label: String,
            esc: Bool,
            cpy: Bool,
            noD: Bool,
            frz: Bool
        ) {
            if reflect.isEscapable(T) != esc {
                compileError(label ++ ": isEscapable mismatch")
            }
            if reflect.isLocal(T) != (not esc) {
                compileError(label ++ ": isLocal mismatch")
            }
            if reflect.isCopyable(T) != cpy {
                compileError(label ++ ": isCopyable mismatch")
            }
            if reflect.isNoDeinit(T) != noD {
                compileError(label ++ ": isNoDeinit mismatch")
            }
            if reflect.hasDeinit(T) != (not noD) {
                compileError(label ++ ": hasDeinit mismatch")
            }
            if reflect.isFrozen(T) != frz {
                compileError(label ++ ": isFrozen mismatch")
            }
        }

        comptime {
            // Primitives and Range/ClosedRange
            checkCaps<Int>("Int", true, true, true, true)
            checkCaps<String>("String", true, true, true, true)
            checkCaps<Bool>("Bool", true, true, true, true)
            checkCaps<Range<Int>>("Range<Int>", true, true, true, true)
            checkCaps<ClosedRange<Int>>("ClosedRange<Int>", true, true, true, true)

            // Borrows
            checkCaps<view Int>("view Int", false, true, true, false)
            checkCaps<view WorkItem>("view WorkItem", false, true, true, false)
            checkCaps<mut Int>("mut Int", false, false, true, false)
            checkCaps<mut WorkItem>("mut WorkItem", false, false, true, false)

            // Non-owning slices, iterators, StringSlice
            checkCaps<local Slice<Int>>("Slice<Int>", false, true, true, false)
            checkCaps<local Slice<WorkItem>>("Slice<WorkItem>", false, true, true, false)
            checkCaps<local MutSlice<Int>>("MutSlice<Int>", false, false, true, false)
            checkCaps<local MutSlice<WorkItem>>("MutSlice<WorkItem>", false, false, true, false)
            checkCaps<local SliceIter<Int>>("SliceIter<Int>", false, true, true, false)
            checkCaps<local SliceIter<WorkItem>>("SliceIter<WorkItem>", false, true, true, false)
            checkCaps<local MutSliceIter<Int>>("MutSliceIter<Int>", false, false, true, false)
            checkCaps<local MutSliceIter<WorkItem>>("MutSliceIter<WorkItem>", false, false, true, false)
            checkCaps<local StringSlice>("StringSlice", false, true, true, false)

            // Local type with deinit
            checkCaps<Guard<view Int>>("Guard<view Int>", false, false, false, false)

            // Heap pointers
            checkCaps<single const ptr Int>("single const ptr Int", true, false, true, false)
            checkCaps<single mut ptr Int>("single mut ptr Int", true, false, true, false)
            checkCaps<single const ptr WorkItem>("single const ptr WorkItem", true, false, false, false)
            checkCaps<single mut ptr WorkItem>("single mut ptr WorkItem", true, false, false, false)
            checkCaps<multiple const ptr Int>("multiple const ptr Int", true, true, true, true)
            checkCaps<sync mut ptr Counter>("sync mut ptr Counter", true, true, true, false)
            checkCaps<sync const ptr Counter>("sync const ptr Counter", true, true, true, false)

            // Conditionally local generics and Result<Void, E>
            checkCaps<Optional<view Int>>("Optional<view Int>", false, true, true, false)
            checkCaps<Optional<mut Int>>("Optional<mut Int>", false, false, true, false)
            checkCaps<Result<Void, Int>>("Result<Void, Int>", true, true, true, true)
            checkCaps<Result<Void, view Int>>("Result<Void, view Int>", false, true, true, false)

            // Tuples
            checkCaps<(local Slice<Int>, Int)>("(local Slice<Int>, Int)", false, true, true, false)
            checkCaps<(mut Int, Int)>("(mut Int, Int)", false, false, true, false)
            checkCaps<(Int, single const ptr Int)>("(Int, single const ptr Int)", true, false, true, false)

            // Resource handles
            checkCaps<Invocation<Int>>("Invocation<Int>", true, false, false, false)
            checkCaps<LiThreadHandle<Int>>("LiThreadHandle<Int>", true, false, false, false)

            // Closures / function types
            checkCaps<@effects(Pure) (Int) -> Int>("pure fn", true, true, true, true)
            checkCaps<@effects(IO.Console) (Int) -> Int>("io fn", true, true, true, false)
            checkCaps<single const ptr (Int) -> Int>("owned closure", true, false, false, false)
            checkCaps<view (Int) -> Int>("local closure", false, true, true, false)
        }

        fn main() {
            let r := Region()
            println(r.checkLink())
        }
        """
        let output = try await compileAndRun(source)
        XCTAssertEqual(output, "true\n")
    }

    func testGenericLatticeBoundsAndLocalPolymorphism() async throws {
        let source = """
        struct WorkItem {
            id: Int
            deinit {}
        }

        local object Guard<local? T> {
            let value: T
            deinit {}
        }

        typespec Key = Escapable & Copyable & Equatable
        typespec Storable = Escapable & NoDeinit

        struct Pair<local? A, local? B> {
            first: A
            second: B
        }

        fn acceptEscapable<T>(x: view T) -> Bool {
            return forwardEsc(x)
        }
        fn forwardEsc<U: Escapable>(x: view U) -> Bool = true

        fn acceptStorable<T: NoDeinit>(x: view T) -> Bool {
            return forwardStorable(x)
        }
        fn forwardStorable<U: Storable>(x: view U) -> Bool = true

        fn acceptKey<T: Key>(a: T, b: T) -> Bool = a == b

        @lifetime(copy x)
        fn dup<local? T: Copyable>(x: T) -> Pair<T, T> = Pair<T, T>(first: x, second: x)

        fn acceptLocalNoDeinit<local? T: NoDeinit>(x: T) -> Bool = true

        fn main() {
            let n := 42
            println(acceptEscapable(n))
            println(acceptStorable(n))
            println(acceptKey(7, 7))

            let p: single const ptr Int := 5
            println(acceptStorable(p))

            let v: view Int := n
            println(acceptLocalNoDeinit(v))
            let pairV := dup(v)
            println(pairV.first == pairV.second)

            var items: Array<WorkItem> := [WorkItem(id: 1)]
            let sl := items.asSlice()
            println(acceptLocalNoDeinit(sl))
            let pairS := dup(sl)
            println(pairS.first.count() == pairS.second.count())
        }
        """
        let output = try await compileAndRun(source)
        XCTAssertEqual(output, "true\ntrue\ntrue\ntrue\ntrue\ntrue\ntrue\ntrue\n")
    }

    func testContradictoryBoundsAndSealedTypespecEnforcement() async {
        // Custom typespec refining Escapable
        await assertCompileFails("""
        typespec MyEsc = Escapable & Copyable
        fn f<local? T: MyEsc>(x: T) {}
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "Escapable")

        // Cannot redefine or implement Escapable / Copyable / NoDeinit / Frozen
        for spec in ["Escapable", "Copyable", "NoDeinit", "Frozen"] {
            await assertCompileFails("""
            typespec \(spec) = object { fn x() -> Int }
            fn main() {}
            """, matching: { if case .cannotRedefineBuiltInTypespec = $0.kind { return true }; return false })

            await assertCompileFails("""
            struct S implements \(spec) { x: Int }
            fn main() {}
            """, matching: { if case .cannotImplementSealedTypespec = $0.kind { return true }; return false })
        }

        // Passing <local? T: NoDeinit> to Storable (= Escapable & NoDeinit) fails
        await assertCompileFails("""
        typespec Storable = Escapable & NoDeinit
        fn needStorable<local? U: Storable>(x: U) {}
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "Escapable")

        // Reject Guard<view Int> for <local? T: NoDeinit>
        await assertCompileFails("""
        local object Guard<local? T> {
            let value: T
            deinit {}
        }
        fn check<local? T: NoDeinit>(x: T) -> Bool = true
        fn main() {
            let n := 10
            let g := Guard<view Int>(value: n)
            let _ := check(g)
        }
        """, matching: { if case .constraintNotSatisfied = $0.kind { return true }; return false }, containing: "NoDeinit")

        // Reject mut Int / MutSlice / single const ptr Int for <local? T: Copyable>
        await assertCompileFails("""
        fn dup<local? T: Copyable>(x: T) {}
        fn main() {
            var n := 10
            let m: mut Int := mut n
            dup(m)
        }
        """, matching: { if case .constraintNotSatisfied = $0.kind { return true }; return false }, containing: "Copyable")

        await assertCompileFails("""
        fn dup<local? T: Copyable>(x: T) {}
        fn main() {
            let p: single const ptr Int := 10
            dup(p)
        }
        """, matching: { if case .constraintNotSatisfied = $0.kind { return true }; return false }, containing: "Copyable")
    }

    func testSinglePtrLinkSyncAndNewtypeRules() async throws {
        // Explicit U: Escapable on single (const | mut) ptr
        await assertCompileFails("""
        fn bad<local? T>(x: T) {
            let _ : single const ptr T := 0
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileFails("""
        fn main() {
            let n := 1
            let _ : single mut ptr Optional<view Int> := Some(n)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // link U requires Escapable & NoDeinit
        await assertCompileFails("""
        isolated object Bad<local? T: NoDeinit> {
            isolated var head: Optional<link T> := None
            public fn init() {}
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "Escapable")

        // synchronized object rejects link U, Array<link U>, and <local? T: NoDeinit>
        await assertCompileFails("""
        synchronized object BadSync<local? T: NoDeinit> {
            isolated var value: T
            public fn init(value: T) { self.value := value }
        }
        fn main() {}
        """, matching: { if case .synchronizedObjectError = $0.kind { return true }; return false }, containing: "Escapable")

        // synchronized object allows NoDeinit isolated object field
        let okSync = """
        @effects(Contained)
        isolated object IsoBox {
            isolated var head: Optional<link Node> := None
            public fn init() {}
            public mutating fn set(v: Int) { self.head := Some(Node(v: v)) }
        } where {
            struct Node { v: Int }
        }
        @effects(Contained)
        synchronized object Holder {
            isolated var box: IsoBox
            public fn init() { self.box := IsoBox() }
            public mutating fn update(v: Int) { self.box.set(v) }
        }
        fn main() {
            let h := Holder()
            h.update(5)
            println("ok")
        }
        """
        let output = try await compileAndRun(okSync)
        XCTAssertEqual(output, "ok\n")

        // newtype forbids link-bearing underlying type inside isolated object where clause
        await assertCompileFails("""
        isolated object BadNewtype {
            public fn init() {}
        } where {
            struct Node { v: Int }
            newtype NodeWrap = link Node
        }
        fn main() {}
        """, matching: { if case .pointerError = $0.kind { return true }; return false }, containing: "link")
    }

    func testLocalClosureCaptureRules() async throws {
        let validSource = """
        struct WorkItem {
            id: Int
            deinit {}
        }

        struct Box { v: Int }

        fn callLocal(f: view @effects(Pure) () -> Int) -> Int = f()

        fn main() {
            let b := Box(v: 41)
            let v: view Box := b
            println(callLocal(fn [v] () -> Int = v.v + 1))

            let items: Array<WorkItem> := [WorkItem(id: 10), WorkItem(id: 20)]
            let sl := items.asSlice()
            println(callLocal(fn [sl] () -> Int = sl.count()))
        }
        """
        let output = try await compileAndRun(validSource)
        XCTAssertEqual(output, "42\n2\n")

        // Local closure rejects Guard<view Int> (!NoDeinit)
        await assertCompileFails("""
        local object Guard<local? T> {
            let value: T
            deinit {}
        }
        fn callLocal(f: view @effects(Pure) () -> Int) -> Int = f()
        fn main() {
            let n := 1
            let g := Guard<view Int>(value: n)
            let _ := callLocal(fn [g] () -> Int = 1)
        }
        """, matching: { if case .closureError = $0.kind { return true }; return false }, containing: "NoDeinit")

        // Local closure rejects MutSlice<Int> (!Copyable)
        await assertCompileFails("""
        fn callLocal(f: view @effects(Pure) () -> Int) -> Int = f()
        fn main() {
            var items: Array<Int> := [1, 2]
            var ms := items.asMutSlice()
            let _ := callLocal(fn [ms] () -> Int = ms.count())
        }
        """, matching: { if case .closureError = $0.kind { return true }; return false }, containing: "Copyable")

        // Local closure rejects combining view capture with [take p]
        await assertCompileFails("""
        struct Box { v: Int }
        fn callLocal(f: view @effects(Pure) () -> Int) -> Int = f()
        fn main() {
            let b := Box(v: 1)
            let v: view Box := b
            let p: single const ptr Box := Box(v: 2)
            let _ := callLocal(fn [v, take p] () -> Int = v.v + p.v)
        }
        """, matching: { if case .closureError = $0.kind { return true }; return false }, containing: "local erased closures ('view (...) -> R') cannot use '[take")
    }

    func testOptionalAndResultMethodGatingWithLattice() async throws {
        // Optional<view Int> and Result<view Int, String> disallow Escapable & Copyable methods
        await assertCompileFails("""
        fn main() {
            let n := 5
            let opt: Optional<view Int> := Some(n)
            let _ := opt.unwrapOr(n)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileFails("""
        fn main() {
            let n := 5
            let res: Result<view Int, String> := Ok(n)
            let _ := res.ok()
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        // Result<Void, Int> satisfies Frozen and exposes err()
        let okVoid = """
        fn main() {
            let r: Result<Void, Int> := Err(7)
            match r.err() {
                Some(e) => println(e)
                None => {}
            }
        }
        """
        let output = try await compileAndRun(okVoid)
        XCTAssertEqual(output, "7\n")
    }
}
