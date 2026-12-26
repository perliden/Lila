import XCTest
@testable import LilaCompiler

final class BorrowingAndExclusivityTests: LilaTestCase {
    // MARK: - 1. Universal `self` / `mut` escape guard & bare `mut` reassignment

    func testNEG_bareMutWholeSlotReassignmentEscapeGuards() {
        // Concrete local composite
        SoundnessTestSupport.assertCompileError("""
        local struct Box { v: view Int }
        fn escape(m: mut Box) {
            let x := 1
            m := Box(v: x)
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Generic `<local? T>`
        SoundnessTestSupport.assertCompileError("""
        fn escape<local? T>(m: mut T, x: T) {
            m := x
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Outer-scope `mut` alias
        SoundnessTestSupport.assertCompileError("""
        local struct Box { v: view Int }
        fn main() {
            let outer := 1
            var outerBox := Box(v: outer)
            let m: mut Box := mut outerBox
            if true {
                let inner := 2
                m := Box(v: inner)
            }
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Drop-site deinit effect check on bare `mut` overwrite inside narrowed `@sideEffects(Contained)`
        SoundnessTestSupport.assertCompileError("""
        struct Loud { id: Int, deinit { println(self.id) } }
        @sideEffects(Contained)
        fn overwrite(m: mut Loud) {
            m := Loud(id: 2)
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }
    }

    func testRUN_validWholeSlotMutReassignmentAndStraightLineUnlock() async throws {
        let source = """
        struct Data { v: Int }
        fn main() {
            var slot: single const ptr Data := Data(v: 1)
            {
                let m: mut (single const ptr Data) := mut slot
                m := Data(v: 2)
            }
            println(slot.v)

            // Straight-line reassignment still releases previous lock on `a`
            var a := [1, 2, 3]
            var b := [4, 5, 6]
            var s := a.slice(0, 2)
            s := b.slice(0, 2)
            a.add(9)
            println(s.get(0))
            println(a.count())
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "2\n4\n4\n")
    }

    // MARK: - 2. Branch/loop borrow-lock & `localProvenance` join regressions

    func testNEG_conditionalAndLoopSliceReassignmentKeepsOldLock() {
        // `if cond` reassigns `s`, but when `cond == false`, `s` still borrows `a`
        SoundnessTestSupport.assertCompileError("""
        fn f(cond: Bool) {
            var a := [1, 2, 3]
            var b := [4, 5, 6]
            var s := a.slice(0, 2)
            if cond {
                s := b.slice(0, 2)
            }
            a.clear()
            let _ := s.get(0)
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // `while` loop reassigns `ms`, but 0 iterations keeps `ms` borrowing `a`
        SoundnessTestSupport.assertCompileError("""
        fn f(cond: Bool) {
            var a := [1, 2, 3]
            var b := [4, 5, 6]
            var ms := a.mutSlice(0, 2)
            var done := false
            while cond and not done {
                ms := b.mutSlice(0, 2)
                done := true
            }
            a.set(0, 99)
            let _ := ms.get(0)
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }
    }

    // MARK: - 3. Sibling-disjoint lock groups, `DestructureProvenanceSplit`, & exclusivity

    func testRUN_splitAtMutNestedAndCursorLockPreserved() async throws {
        let source = """
        @lifetime(mut arr)
        fn firstHalf(arr: mut Array<Int>) -> local MutSlice<Int> {
            var ms := arr.mutSlice(0, 4)
            let (var l, var r) := ms.splitAtMut(2)
            r.set(0, 30)
            l.set(0, 10)
            return l
        }

        fn main() {
            var xs := [1, 2, 3, 4]
            {
                let h := firstHalf(mut xs)
                println(h.get(0))
            }
            println(xs[2])

            // Self-narrowing skips cursorLock
            var ms := xs.asMutSlice()
            ms := ms.mutSlice(1, 3)
            println(ms.count())
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "10\n30\n2\n")
    }

    func testNEG_overlappingPathsMutSliceIterAndBoundsTraps() async {
        // Overlapping paths in tuple literal
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            var xs := [1, 2, 3]
            let _ := (xs.atMut(0), xs.atMut(1))
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // MutSliceIter double `.next()`
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            var xs := [1, 2]
            var it := xs.iterMut()
            let _a := it.next()
            let _b := it.next()
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Runtime trap: splitAtMut mid > len
        await SoundnessTestSupport.assertRuntimeError("""
        fn main() {
            var xs := [1, 2]
            let _ := xs.splitAtMut(5)
        }
        """) { err in
            guard case .trap = err.kind else {
                return XCTFail("Expected trap, got \(err)")
            }
        }

        // Runtime trap: mid-UTF-8 StringSlice.subslice
        await SoundnessTestSupport.assertRuntimeError("""
        open std.string { asSlice }
        fn main() {
            let s := asSlice("é")
            let _ := s.subslice(0, 1)
        }
        """) { err in
            guard case .invalidControlFlow(let msg) = err.kind else {
                return XCTFail("Expected invalidControlFlow, got \(err)")
            }
            XCTAssertTrue(msg.contains("UTF-8 scalar boundary"), msg)
        }
    }

    // MARK: - 4. Transitive deep immutability, `link`, `derivedThroughLink`, & `Globals` locks

    func testNEG_deepImmutabilityTupleLinkAndDerivedThroughLinkDestructure() {
        // Regression: view (single mut ptr Item, Int) must NOT permit v.0.x := 99
        SoundnessTestSupport.assertCompileError("""
        struct Item { x: Int }
        fn bad(v: view (single mut ptr Item, Int)) {
            v.0.x := 99
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Regression: `let (a, _) := (n, 1); return a` in public method of isolated object preserves `derivedThroughLink`
        SoundnessTestSupport.assertCompileError("""
        struct Node { val: Int }
        isolated object Graph {
            var head: Optional<link Node>
            public fn init() { self.head := None }
            @lifetime(self)
            public fn leak() -> view Node {
                match self.head {
                    Some(n) => {
                        let (a, _) := (n, 1)
                        return a
                    }
                    None => { panic("empty") }
                }
            }
        }
        fn main() {}
        """) { err in
            guard case .isolationError = err.kind else {
                return XCTFail("Expected isolationError, got \(err)")
            }
        }

        // Regression: mutating through temporary `mut (link Node)`
        SoundnessTestSupport.assertCompileError("""
        struct Node { val: Int }
        isolated object Graph {
            var nodes: Array<link Node>
            public fn init() { self.nodes := [] }
            public mutating fn bad() {
                self.nodes.atMut(0).val := 99
            }
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Regression: multi-level path `m.w.linkField.val := 99`
        SoundnessTestSupport.assertCompileError("""
        struct Node { val: Int }
        isolated object Graph {
            var w: Wrapper
            public fn init() { self.w := Wrapper(linkField: Node(val: 1)) }
            isolated mutating fn bad() {
                let mw: mut Wrapper := mut self.w
                mw.linkField.val := 99
            }
        } where {
            struct Wrapper { linkField: link Node }
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }
    }
}
