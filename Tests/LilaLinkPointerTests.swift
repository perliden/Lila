import XCTest
@testable import LilaCompiler

final class LilaLinkPointerTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        matching check: (LilaCompileError) -> Bool,
        expectedDescription: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileErr = error as? LilaCompileError, check(compileErr) else {
                XCTFail("Expected \(expectedDescription), got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                let msg = String(describing: compileErr)
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected \(expectedDescription) containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertPointerError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertCompileError(
            source,
            matching: { if case .pointerError = $0.kind { return true }; return false },
            expectedDescription: "pointerError",
            containing: substring,
            file: file,
            line: line
        )
    }

    private func assertSyntaxError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            let msg: String
            if let parseErr = error as? LilaParseError {
                msg = parseErr.message
            } else if let synErr = error as? LilaSyntaxError {
                msg = synErr.message
            } else {
                XCTFail("Expected LilaParseError/LilaSyntaxError, got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected syntax error containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. DoublyLinkedList, Cyclic Graphs, Tree & `multiple mut ptr` Synonym

    func testDoublyLinkedListCyclicGraphTreeAndMultipleMutPtrSynonym() async throws {
        let source = """
        isolated object DoublyLinkedList<T: NoDeinit & Equatable> {
            var head: Optional<link DllNode<T>>
            var tail: Optional<multiple mut ptr DllNode<T>>

            public fn init() {
                self.head := None
                self.tail := None
            }

            public mutating fn pushBack(val: T) {
                let node: link DllNode<T> := DllNode<T>(value: val, prev: self.tail, next: None)
                match self.tail {
                    Some(t) => {
                        t.next := Some(node)
                    }
                    None => {
                        self.head := Some(node)
                    }
                }
                self.tail := Some(node)
            }

            public fn count() -> Int {
                match self.head {
                    Some(node) => { return countChain(node) }
                    None => { return 0 }
                }
            }

            public mutating fn connectCircular() {
                self.linkEnds(self.head, self.tail)
            }

            public mutating fn verifyCircularSteps(steps: Int) -> Bool {
                return self.checkCycleIdentity(self.head, self.tail, steps)
            }

            mutating fn checkCycleIdentity(
                headOpt: Optional<link DllNode<T>>,
                tailOpt: Optional<link DllNode<T>>,
                steps: Int
            ) -> Bool {
                match headOpt {
                    Some(h) => {
                        match tailOpt {
                            Some(t) => {
                                var back := false
                                match t.next {
                                    Some(n) => { back := n == h }
                                    None => {}
                                }
                                var fwd := false
                                match h.prev {
                                    Some(p) => { fwd := p == t }
                                    None => {}
                                }
                                let walkOk := self.walkNextMatches(h, steps, h.value)
                                return back and fwd and walkOk
                            }
                            None => { return false }
                        }
                    }
                    None => { return false }
                }
            }

            fn walkNextMatches(cur: view DllNode<T>, steps: Int, targetVal: T) -> Bool {
                if steps == 0 {
                    return cur.value == targetVal
                }
                match cur.next {
                    Some(nxt) => { return self.walkNextMatches(nxt, steps - 1, targetVal) }
                    None => { return false }
                }
            }

            mutating fn linkEnds(a: Optional<link DllNode<T>>, b: Optional<link DllNode<T>>) {
                match a {
                    Some(first) => {
                        match b {
                            Some(last) => {
                                first.prev := Some(last)
                                last.next := Some(first)
                            }
                            None => {}
                        }
                    }
                    None => {}
                }
            }
        } where {
            struct DllNode<T: NoDeinit> {
                value: T
                prev: Optional<link DllNode<T>>
                next: Optional<link DllNode<T>>
            }

            fn countChain<T: NoDeinit>(node: view DllNode<T>) -> Int {
                match node.next {
                    Some(nextNode) => { return 1 + countChain(nextNode) }
                    None => { return 1 }
                }
            }
        }

        isolated object CyclicGraph {
            var entry: Optional<link GNode>

            public fn init() {
                self.entry := None
            }

            public mutating fn buildCycle() {
                let a: link GNode := GNode(id: 1, peer: None)
                let b: link GNode := GNode(id: 2, peer: Some(a))
                a.peer := Some(b)
                self.entry := Some(a)
            }

            public fn cycleSum() -> Int {
                match self.entry {
                    Some(a) => {
                        match a.peer {
                            Some(b) => {
                                match b.peer {
                                    Some(back) => { return a.id + b.id + back.id }
                                    None => { return 0 }
                                }
                            }
                            None => { return 0 }
                        }
                    }
                    None => { return 0 }
                }
            }
        } where {
            struct GNode {
                id: Int
                peer: Optional<link GNode>
            }
        }

        fn main() {
            var list := DoublyLinkedList<Int>()
            list.pushBack(10)
            list.pushBack(20)
            list.pushBack(30)
            println(list.count())
            list.connectCircular()
            println(list.verifyCircularSteps(3))

            var g := CyclicGraph()
            g.buildCycle()
            println(g.cycleSum())
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "3\ntrue\n4\n")
    }

    // MARK: - 2. Contextual Keyword `link` & Grammar

    func testContextualKeywordLinkPositiveAndNegative() async throws {
        let validSource = """
        struct Holder {
            link: Int
        }

        isolated object Chain {
            var count: Int := 0

            public fn init() {}

            public mutating fn add(link: Int) -> Int {
                self.count := self.count + link
                return self.count
            }

            public fn link() -> Int {
                return self.count
            }
        }

        fn main() {
            let link := 4
            var c := Chain()
            let res := c.add(link: link)
            let h := Holder(link: res)
            var sum := 0
            for link in [1, 2, h.link] {
                sum := sum + link
            }
            println(c.link())
            println(sum)
        }
        """
        let output = try await run(validSource)
        XCTAssertEqual(output, "4\n7\n")

        // Disallowed as user-defined type name
        for decl in [
            "struct link { x: Int }",
            "object link { public let x: Int := 1 }",
            "union link = Empty | Val(Int)",
            "alias link = Int",
            "newtype link = Int"
        ] {
            let bad = """
            \(decl)
            fn main() {}
            """
            await assertSyntaxError(bad, containing: "link")
        }

        // `link ptr T` and `link (P) -> R` rejected at parse time
        let linkPtrBad = """
        isolated object Box {
            var p: Optional<link ptr Int>
            public fn init() { self.p := None }
        }
        fn main() {}
        """
        await assertSyntaxError(linkPtrBad)

        let linkFnBad = """
        isolated object Box {
            var f: Optional<link (Int) -> Int>
            public fn init() { self.f := None }
        }
        fn main() {}
        """
        await assertSyntaxError(linkFnBad)
    }

    // MARK: - 3. Confinement, Signatures & Mandatory `fn init`

    func testConfinementSignatureRulesAndMandatoryInit() async throws {
        // Outside isolated object
        let topLevelBad = """
        struct Node { v: Int }
        fn bad(x: link Node) {}
        fn main() {}
        """
        await assertPointerError(topLevelBad, containing: "link")

        let globalBad = """
        let g: Optional<multiple mut ptr Int> := None
        fn main() {}
        """
        await assertPointerError(globalBad, containing: "link")

        let regularObjBad = """
        object Regular {
            var p: Optional<link Int> := None
        }
        fn main() {}
        """
        await assertPointerError(regularObjBad, containing: "link")

        // Public field, public method, init, operator, where fn, assoc type
        let publicFieldBad = """
        isolated object Box {
            public let p: Optional<link Int>
            public fn init() { self.p := None }
        }
        fn main() {}
        """
        await assertPointerError(publicFieldBad, containing: "link")

        let publicMethodBad = """
        isolated object Box {
            public fn init() {}
            public fn expose() -> link Int { return 1 }
        }
        fn main() {}
        """
        await assertPointerError(publicMethodBad, containing: "link")

        let initParamBad = """
        isolated object Box {
            public fn init(x: link Int) {}
        }
        fn main() {}
        """
        await assertPointerError(initParamBad, containing: "link")

        let operatorBad = """
        isolated object Box {
            public fn init() {}
            public operator +(a: Self, b: link Int) -> Self = Box()
        }
        fn main() {}
        """
        await assertPointerError(operatorBad, containing: "link")

        let whereFnBad = """
        isolated object Box {
            public fn init() {}
        } where {
            struct Node { v: Int }
            fn bad(n: link Node) -> Int = n.v
        }
        fn main() {}
        """
        await assertPointerError(whereFnBad, containing: "link")

        // Mandatory explicit `fn init` when field mentions `link` (even with default initializer)
        let missingInitBad = """
        isolated object Box {
            var head: Optional<link Node> := None
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertPointerError(missingInitBad, containing: "explicit 'fn init'")
    }

    // MARK: - 4. Pointee Restrictions, NoDeinit & Frozen

    func testPointeeValidationNoDeinitAndFrozen() async throws {
        // Positive: NoDeinit satisfied by link and isolated object holding link (when no deinit & pointee NoDeinit)
        let okSource = """
        isolated object Bag {
            var root: Optional<link Leaf>

            public fn init() {
                self.root := Some(Leaf(v: 7))
            }

            public fn isRootNoDeinit() -> Bool {
                return comptime reflect.isNoDeinit(Leaf)
            }
        } where {
            struct Leaf { v: Int }
        }

        fn checkNoDeinit<T: NoDeinit>(x: view T) -> Bool = true

        fn main() {
            let b := Bag()
            println(checkNoDeinit(b))
            println(b.isRootNoDeinit())
            comptime {
                assert(reflect.isNoDeinit(Bag) == true, "Bag should be NoDeinit")
                assert(reflect.isFrozen(Bag) == false, "Bag is not Frozen")
            }
        }
        """
        let out = try await run(okSource)
        XCTAssertEqual(out, "true\ntrue\n")

        // Negative: pointee has deinit
        let deinitPointeeBad = """
        struct Res {
            x: Int
            deinit {}
        }
        isolated object Box {
            var r: Optional<link Res>
            public fn init() { self.r := None }
        }
        fn main() {}
        """
        await assertPointerError(deinitPointeeBad, containing: "NoDeinit")

        // Negative: nested isolated object behind link
        let nestedIsoBad = """
        isolated object Inner {
            var x: Int := 0
            public fn init() {}
        }
        isolated object Outer {
            var p: Optional<link Inner>
            public fn init() { self.p := None }
        }
        fn main() {}
        """
        await assertCompileError(
            nestedIsoBad,
            matching: { if case .isolationError = $0.kind { return true }; return false },
            expectedDescription: "isolationError",
            containing: "isolated object"
        )

        // Negative: sync mut ptr reachable behind link
        let syncBehindLinkBad = """
        @sideEffects(Contained)
        synchronized object SyncBox {
            isolated var x: Int := 0
            public fn get() -> Int = self.x
        }
        isolated object Outer {
            var p: Optional<link Holder>
            public fn init() { self.p := None }
        } where {
            struct Holder {
                s: sync mut ptr SyncBox
            }
        }
        fn main() {}
        """
        await assertPointerError(syncBehindLinkBad, containing: "sync")

        // Negative: link-containing type is NOT Frozen (cannot put in multiple const ptr)
        let notFrozenBad = """
        isolated object Box {
            var p: Optional<link Int>
            public fn init() { self.p := None }
            mutating fn freeze() {
                let s := S(p: Node(v: 1))
                let shared: multiple const ptr S := s
            }
        } where {
            struct Node { v: Int }
            struct S { p: link Node }
        }
        fn main() {}
        """
        await assertPointerError(notFrozenBad, containing: "link")
    }

    // MARK: - 5. Equality & Printing

    func testEqualityAndPrintingRulesForLink() async throws {
        let eqOk = """
        open std.collections

        isolated object Pool {
            var arr: Array<link Node> := []

            public fn init() {}

            public mutating fn testIdentity() -> String {
                let a: link Node := Node(v: 1)
                let b: link Node := Node(v: 1)
                let aAlias := a
                self.arr.add(a)
                self.arr.add(b)
                let va: view (link Node) := self.arr.at(0)
                let vb: view (link Node) := self.arr.at(1)
                let va2: view (link Node) := aAlias
                let optA: Optional<link Node> := Some(a)
                let optB: Optional<link Node> := Some(b)
                let optA2: Optional<link Node> := Some(aAlias)
                let s1 := (a == aAlias) and (a != b)
                let s2 := (va == va2) and (va != vb)
                let s3 := (optA == optA2) and (optA != optB)
                if s1 and s2 and s3 { return "ok" }
                return "fail"
            }
        } where {
            struct Node { v: Int }
        }

        fn main() {
            var p := Pool()
            println(p.testIdentity())
        }
        """
        let out = try await run(eqOk)
        XCTAssertEqual(out, "ok\n")

        // Built-in == on link-bearing struct rejected
        let structEqBad = """
        isolated object Pool {
            var p: Optional<Pair>
            public fn init() { self.p := None }
            mutating fn bad() -> Bool {
                let a := Pair(n: Node(v: 1))
                let b := Pair(n: Node(v: 1))
                return a == b
            }
        } where {
            struct Node { v: Int }
            struct Pair { n: link Node }
        }
        fn main() {}
        """
        await assertCompileError(
            structEqBad,
            matching: { if case .isolationError = $0.kind { return true }; return false },
            expectedDescription: "isolationError",
            containing: "=="
        )

        // print on link rejected
        let printBad = """
        @sideEffects(IO, Blocking)
        isolated object Pool {
            var p: link Node
            public fn init() { self.p := Node(v: 1) }
            public fn dump() { println(self.p) }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertCompileError(
            printBad,
            matching: { if case .isolationError = $0.kind { return true }; return false },
            expectedDescription: "isolationError",
            containing: "link"
        )
    }

    // MARK: - 6. Receiver-Gated Mutability, Exclusivity & Cyclic Pass-by-Reference

    func testReceiverGatedMutabilitySingleLockRootAndCyclicMut() async throws {
        let validSource = """
        isolated object Graph {
            var a: link Node
            var b: link Node

            public fn init() {
                let n1: link Node := Node(v: 10, next: None)
                let n2: link Node := Node(v: 20, next: Some(n1))
                n1.next := Some(n2)
                self.a := n1
                self.b := n2
            }

            // Multiple `view` borrows in one call allowed
            public fn compareBoth() -> Bool {
                return sameVal(self.a, self.b)
            }

            // Rebinding local `var cur: Optional<link Node>` allowed even in non-mutating `fn`
            public fn walkSum(steps: Int) -> Int {
                var cur: Optional<link Node> := Some(self.a)
                var total := 0
                var i := 0
                while i < steps {
                    match cur {
                        Some(n) => {
                            total := total + n.v
                            cur := n.next
                        }
                        None => { break }
                    }
                    i := i + 1
                }
                return total
            }

            // `let n: link Node` allows pointee mutation & `mut n` in mutating fn; cyclic `mut` passes by reference
            public mutating fn mutateCycle() {
                let localHandle: link Node := self.a
                bumpNode(mut localHandle, 5)
            }

            public mutating fn swapEndsViaIsolated() {
                self.relink(self.a, self.b)
            }

            mutating fn relink(x: link Node, y: link Node) {
                x.v := x.v + 1
                y.v := y.v + 2
            }
        } where {
            struct Node {
                v: Int
                next: Optional<link Node>
            }

            fn sameVal(x: view Node, y: view Node) -> Bool = x.v == y.v

            fn bumpNode(n: mut Node, delta: Int) -> Void {
                n.v := n.v + delta
            }
        }

        fn main() {
            var g := Graph()
            println(g.compareBoth())
            g.mutateCycle()
            println(g.walkSum(3))
            g.swapEndsViaIsolated()
            println(g.walkSum(2))
        }
        """
        let out = try await run(validSource)
        // Initially a=10, b=20; mutateCycle => a=15; walk 3 steps: 15+20+15 = 50; relink => a=16, b=22 => walk 2 steps: 16+22 = 38
        XCTAssertEqual(out, "false\n50\n38\n")

        // Pointee mutation in non-mutating fn rejected
        let readOnlyMutateBad = """
        isolated object G {
            var a: link Node
            public fn init() { self.a := Node(v: 1) }
            public fn bad() { self.a.v := 2 }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertCompileError(
            readOnlyMutateBad,
            matching: { if case .mutatingInNonMutatingMethod(let m) = $0.kind { return m == "v" }; return false },
            expectedDescription: "mutatingInNonMutatingMethod",
            containing: "v"
        )

        // `mut n` in non-mutating fn rejected
        let readOnlyMutBorrowBad = """
        isolated object G {
            var a: link Node
            public fn init() { self.a := Node(v: 1) }
            public fn bad() {
                let n := self.a
                touch(mut n)
            }
        } where {
            struct Node { v: Int }
            fn touch(x: mut Node) -> Void { x.v := 2 }
        }
        fn main() {}
        """
        await assertPointerError(readOnlyMutBorrowBad)

        // Two `mut` borrows from same isolated object rejected (single lock root)
        let twoMutBad = """
        isolated object G {
            var a: link Node
            var b: link Node
            public fn init() {
                self.a := Node(v: 1)
                self.b := Node(v: 2)
            }
            public mutating fn bad() {
                pairMut(mut self.a, mut self.b)
            }
        } where {
            struct Node { v: Int }
            fn pairMut(x: mut Node, y: mut Node) -> Void { x.v := y.v }
        }
        fn main() {}
        """
        await assertPointerError(twoMutBad)

        // `mut` + `view` from same isolated object rejected (single lock root)
        let mutAndViewBad = """
        isolated object G {
            var a: link Node
            var b: link Node
            public fn init() {
                self.a := Node(v: 1)
                self.b := Node(v: 2)
            }
            public mutating fn bad() {
                mix(mut self.a, self.b)
            }
        } where {
            struct Node { v: Int }
            fn mix(x: mut Node, y: view Node) -> Void { x.v := y.v }
        }
        fn main() {}
        """
        await assertPointerError(mutAndViewBad)
    }

    // MARK: - 7. Traversal Downgrading, `match`, Containers, Closures & Public Non-Escape

    func testTraversalDowngradingMatchContainersClosuresAndNonEscape() async throws {
        let validSource = """
        open std.collections

        isolated object Store {
            var head: Optional<link Node>
            var arr: Array<link Node> := []
            var tagged: link TagUnion
            var nums: Array<Int> := [10, 20, 30]

            public fn init() {
                let n1: link Node := Node(v: 1, next: None)
                let n2: link Node := Node(v: 2, next: Some(n1))
                self.head := Some(n2)
                self.arr.add(n1)
                self.arr.add(n2)
                self.tagged := TagUnion.Item(42)
            }

            // Local `view` alias & non-escaping local closure capturing `link` + Part 2A `@lifetime(self)` on non-link field
            public fn readChecks() -> Int {
                var acc := 0
                match self.head {
                    Some(h) => {
                        acc := acc + applyFn(fn [h] (mult: Int) -> Int {
                            return h.v * mult
                        }, 3)
                    }
                    None => {}
                }
                match self.tagged {
                    TagUnion.Item(x) => { acc := acc + x }
                    TagUnion.Empty => {}
                }
                let s := self.nums.asSlice()
                return acc + s[0]
            }

            @lifetime(self)
            public fn sliceNums() -> local Slice<Int> = self.nums.asSlice()

            // `mutating fn` matching directly on `self.head` binds `link Node` by value without Read lock
            public mutating fn mutMatchAndArraySlot() -> Int {
                match self.head {
                    Some(h) => {
                        h.v := h.v + 10
                    }
                    None => {}
                }
                var oldV := 0
                {
                    let slot: mut (link Node) := self.arr.atMut(0)
                    oldV := slot.v
                }
                let updated: link Node := Node(v: oldV + 99, next: None)
                self.arr.set(0, updated)
                return self.arr.at(0).v
            }

            // Reading `link` field through `mut Node` downgrades to `view`
            public mutating fn inspectNextViaMut() -> Int {
                match self.head {
                    Some(h) => { return readChild(mut h) }
                    None => { return 0 }
                }
            }
        } where {
            struct Node {
                v: Int
                next: Optional<link Node>
            }

            union TagUnion =
                | Item(value: Int)
                | Empty

            fn applyFn(f: view (Int) -> Int, arg: Int) -> Int = f(arg)

            fn readChild(m: mut Node) -> Int {
                match m.next {
                    Some(child) => { return child.v }
                    None => { return 0 }
                }
            }
        }

        fn main() {
            var s := Store()
            println(s.readChecks())
            {
                let sl := s.sliceNums()
                println(sl[1])
            }
            println(s.inspectNextViaMut())
            println(s.mutMatchAndArraySlot())
        }
        """
        let out = try await run(validSource)
        // readChecks: 2*3 + 42 + 10 = 58; sl[1]=20; inspectNextViaMut: arr[0]/child v=1; mutMatchAndArraySlot: 1+99=100
        XCTAssertEqual(out, "58\n20\n1\n100\n")

        // Single-lock-root lock while `mut (link Node)` is in scope rejects `self` mutation
        let mutLinkBorrowLockBad = """
        open std.collections
        isolated object Store {
            var arr: Array<link Node> := []
            public fn init() { self.arr.add(Node(v: 1)) }
            public mutating fn bad() {
                let slot: mut (link Node) := self.arr.atMut(0)
                self.arr.set(0, Node(v: 2))
            }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertPointerError(mutLinkBorrowLockBad, containing: "slot")

        // Mutating through downgraded `m.next` field inside `mut Node` rejected
        let mutDowngradeWriteBad = """
        isolated object Store {
            var head: Optional<link Node>
            public fn init() { self.head := None }
        } where {
            struct Node { v: Int, next: Optional<link Node> }
            fn bad(m: mut Node) {
                match m.next {
                    Some(c) => { c.v := 99 }
                    None => {}
                }
            }
        }
        fn main() {}
        """
        await assertPointerError(mutDowngradeWriteBad)

        // Mutating through `mut (link Node)` field rejected (must use slot rebinding or direct `link Node`)
        let mutLinkFieldWriteBad = """
        open std.collections
        isolated object Store {
            var arr: Array<link Node> := []
            public fn init() {}
            public mutating fn bad() {
                let s: mut (link Node) := self.arr.atMut(0)
                s.v := 10
            }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertPointerError(mutLinkFieldWriteBad)

        // Public method returning `@lifetime(self)` borrow derived through `link` rejected
        let publicEscapeViaLifetimeBad = """
        struct Node { v: Int }
        isolated object Store {
            var n: link Node
            public fn init() { self.n := Node(v: 5) }
            @lifetime(self)
            public fn expose() -> view Node = self.n
        }
        fn main() {}
        """
        await assertCompileError(
            publicEscapeViaLifetimeBad,
            matching: { if case .isolationError = $0.kind { return true }; return false },
            expectedDescription: "isolationError",
            containing: "link"
        )

        // Escaping closure capturing `link` rejected
        let escapingClosureBad = """
        isolated object Store {
            var n: link Node
            public fn init() { self.n := Node(v: 5) }
            public fn makeClos() -> @sideEffects(Pure) () -> Int {
                let h := self.n
                return @sideEffects(Pure) fn [h] () -> Int { return h.v }
            }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertPointerError(escapingClosureBad, containing: "cannot escape")
    }

    // MARK: - 8. Default Inits, `deinit`, Absorption, Destructive `take`, GC & Cleanup

    func testDefaultInitDeinitAbsorptionTakeRestrictionAndRegionGC() async throws {
        let fixedSource = """
        open std.collections

        struct OwnedNote {
            val: Int
            tag: String
        }

        @sideEffects(IO, Blocking)
        isolated object GraphEngine {
            var sentinel: link ItemNode := ItemNode(val: -1, note: None, next: None)
            var absorbedNote: Optional<link OwnedNote>
            var noteList: Array<link OwnedNote> := []

            public fn init() {
                self.absorbedNote := None
            }

            public mutating fn absorbSeed(take seed: single mut ptr OwnedNote) {
                let absorbed: link OwnedNote := take seed
                self.absorbedNote := Some(absorbed)
            }

            public mutating fn absorbIntoArray(take extra: single mut ptr OwnedNote) {
                self.noteList.add(take extra)
            }

            public mutating fn stressGC(iters: Int) {
                var i := 0
                while i < iters {
                    let temp: link ItemNode := ItemNode(
                        val: i,
                        note: Some(OwnedNote(val: i, tag: "temp")),
                        next: None
                    )
                    temp.next := Some(temp)
                    i := i + 1
                }
            }

            public fn noteVal() -> Int {
                match self.absorbedNote {
                    Some(h) => { return h.val }
                    None => { return 0 }
                }
            }

            public fn arrayHeadVal() -> Int = self.noteList.at(0).val
            public fn sentinelVal() -> Int = self.sentinel.val

            deinit {
                self.sentinel.val := -99
                let closing: link ItemNode := ItemNode(val: 777, note: None, next: Some(self.sentinel))
                println(self.sentinel.val)
                println(closing.val)
            }
        } where {
            struct ItemNode {
                val: Int
                note: Optional<single mut ptr OwnedNote>
                next: Optional<link ItemNode>
            }
        }

        fn main() {
            var eng := GraphEngine()
            println(eng.sentinelVal())
            let s: single mut ptr OwnedNote := OwnedNote(val: 100, tag: "s")
            eng.absorbSeed(take s)
            let extra: single mut ptr OwnedNote := OwnedNote(val: 200, tag: "e")
            eng.absorbIntoArray(take extra)
            eng.stressGC(320)
            println(eng.noteVal())
            println(eng.arrayHeadVal())
        }
        """
        let out = try await run(fixedSource)
        XCTAssertEqual(out, "-1\n100\n200\n-99\n777\n")

        // Absorbing `single const ptr` into `link` rejected
        let constAbsorbBad = """
        struct Node { v: Int }
        isolated object Box {
            var p: Optional<link Node>
            public fn init() { self.p := None }
            public mutating fn bad(take c: single const ptr Node) {
                let x: link Node := take c
                self.p := Some(x)
            }
        }
        fn main() {}
        """
        await assertPointerError(constAbsorbBad, containing: "absorb")

        // Destructive `take` through aliased `link` node rejected
        let destructiveTakeLinkBad = """
        struct Payload { v: Int }
        struct Node { slot: Optional<single mut ptr Payload> }
        isolated object Box {
            var n: link Node
            public fn init() { self.n := Node(slot: None) }
            public mutating fn bad() {
                match take self.n.slot {
                    Some(p) => {}
                    None => {}
                }
            }
        }
        fn main() {}
        """
        await assertPointerError(destructiveTakeLinkBad, containing: "link")
    }

    // MARK: - 9. Reflection & `LiThreads`

    func testReflectionAndLiThreadsTransferability() async throws {
        let validSource = """
        open std.threads

        @sideEffects(IO, Blocking)
        isolated object WorkerGraph {
            var head: Optional<link Node>

            public fn init() {
                let a: link Node := Node(v: 10, next: None)
                let b: link Node := Node(v: 32, next: Some(a))
                a.next := Some(b)
                self.head := Some(a)
            }

            public fn inspectLinkReflection() {
                let isIso := comptime (reflect.pointerAccess(link Node) == ReflectPointerAccess.Isolated)
                let name := comptime reflect.name(link Node)
                let isMut := comptime reflect.isPointerMutable(link Node)
                let isNoD := comptime reflect.isNoDeinit(link Node)
                let isFrz := comptime reflect.isFrozen(link Node)
                println(isIso)
                println(name)
                println(isMut)
                println(isNoD)
                println(isFrz)
            }

            @sideEffects(Pure)
            public fn sumCycle() -> Int {
                match self.head {
                    Some(a) => {
                        match a.next {
                            Some(b) => { return a.v + b.v }
                            None => { return a.v }
                        }
                    }
                    None => { return 0 }
                }
            }

            fn helper(p: link Node) -> Int = p.v
        } where {
            struct Node {
                v: Int
                next: Optional<link Node>
            }
        }

        @sideEffects(Contained)
        fn runOnThread(take g: single mut ptr WorkerGraph) -> Int {
            return g.sumCycle()
        }

        fn main() {
            let inspect := WorkerGraph()
            inspect.inspectLinkReflection()
            let g: single mut ptr WorkerGraph := WorkerGraph()
            let h := std.threads.launch(invocation runOnThread(take g))
            println(std.threads.join(take h))
        }
        """
        let out = try await run(validSource)
        XCTAssertEqual(out, "true\nlink WorkerGraph.where.Node\ntrue\ntrue\nfalse\n42\n")
    }


    // MARK: - Union Construction Link Isolation Consistency

    func testUnionConstructionLinkIsolationConsistentAcrossGenericAndMonomorphicUnions() async throws {
        let genericPayloadFree = """
        union Gen<T> = | Empty | Val(v: T) {
            public fn isEmpty() -> Bool {
                match self {
                    Empty => return true
                    Val(_) => return false
                }
            }
            public fn makeEmpty() -> Gen<T> {
                return Empty
            }
        }
        isolated object Box {
            public fn init() {}
            public fn run() -> Bool {
                let g: Gen<link Node> := Gen<link Node>.Empty
                let e := g.makeEmpty()
                return g.isEmpty() and e.isEmpty()
            }
        } where {
            struct Node { v: Int }
        }
        fn main() {
            let b := Box()
            println(b.run())
        }
        """
        try await assertEqualAsync(try await run(genericPayloadFree), "true\n")

        let genericLinkPayload = """
        union Gen<T> = | Empty | Val(v: T) {
            public fn wrap(v: T) -> Gen<T> {
                return Val(v)
            }
        }
        isolated object Box {
            public fn init() {}
            public fn run() -> Bool {
                let g: Gen<link Node> := Gen<link Node>.Empty
                return true
            }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """
        await assertCompileError(
            genericLinkPayload,
            matching: { if case .isolationError = $0.kind { return true }; return false },
            expectedDescription: "isolationError",
            containing: "cannot construct 'link'-bearing union 'Gen'"
        )

        let monomorphicSibling = """
        isolated object Box {
            public fn init() {}
            public fn makeEmpty() -> Bool {
                let u := Mono.Empty
                match u {
                    Empty => return true
                    NodeVal(_) => return false
                }
            }
            public mutating fn makeNode() -> Bool {
                let u := Mono.NodeVal(n: Node(v: 1))
                match u {
                    Empty => return false
                    NodeVal(n) => return n.v == 1
                }
            }
        } where {
            struct Node { v: Int }
            union Mono = | Empty | NodeVal(n: link Node)
        }
        fn main() {
            var b := Box()
            println(b.makeEmpty())
            println(b.makeNode())
        }
        """
        try await assertEqualAsync(try await run(monomorphicSibling), "true\ntrue\n")

        let monomorphicOutside = """
        isolated object Box {
            public fn init() {}
        } where {
            struct Node { v: Int }
            union Mono = | Empty | NodeVal(n: link Node)
            fn makeEmpty() -> Int {
                let u := Mono.Empty
                return 0
            }
        }
        fn main() {}
        """
        await assertCompileError(
            monomorphicOutside,
            matching: { if case .isolationError = $0.kind { return true }; return false },
            expectedDescription: "isolationError",
            containing: "cannot construct 'link'-bearing union"
        )
    }
}
