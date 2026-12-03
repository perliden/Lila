import XCTest
@testable import LilaCompiler

final class LilaIsolatedObjectsTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertThrowsCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            let msg = "\(error)"
            if let sub = substring {
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected error containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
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

    // MARK: - 1. Doubly Linked List

    func testDoublyLinkedListPushPopAndCyclicTraversal() async throws {
        let source = """
        struct DLLNode {
            value: Int
            prev: Optional<isolated ptr DLLNode>
            next: Optional<isolated ptr DLLNode>
        }

        isolated object DoublyLinkedList {
            var head: Optional<ptr DLLNode> := None
            var tail: Optional<ptr DLLNode> := None
            var count: Int := 0

            public fn init() {
                self.head := None
                self.tail := None
                self.count := 0
            }

            public mutating fn pushBack(val: Int) {
                let node: ptr DLLNode := DLLNode(value: val, prev: self.tail, next: None)
                match self.tail {
                    Some(t) => {
                        t.next := Some(node)
                        self.tail := Some(node)
                    }
                    None => {
                        self.head := Some(node)
                        self.tail := Some(node)
                    }
                }
                self.count := self.count + 1
            }

            public mutating fn pushFront(val: Int) {
                let node: ptr DLLNode := DLLNode(value: val, prev: None, next: self.head)
                match self.head {
                    Some(h) => {
                        h.prev := Some(node)
                        self.head := Some(node)
                    }
                    None => {
                        self.head := Some(node)
                        self.tail := Some(node)
                    }
                }
                self.count := self.count + 1
            }

            public mutating fn popFront() -> Optional<Int> {
                match self.head {
                    None => { return None }
                    Some(h) => {
                        let v := h.value
                        self.head := h.next
                        match h.next {
                            Some(nxt) => { nxt.prev := None }
                            None => { self.tail := None }
                        }
                        self.count := self.count - 1
                        return Some(v)
                    }
                }
            }

            public fn sumForward() -> Int {
                var total := 0
                var cur := self.head
                while true {
                    match cur {
                        None => { return total }
                        Some(n) => {
                            total := total + n.value
                            cur := n.next
                        }
                    }
                }
                return total
            }

            public fn sumBackward() -> Int {
                var total := 0
                var cur := self.tail
                while true {
                    match cur {
                        None => { return total }
                        Some(n) => {
                            total := total + n.value
                            cur := n.prev
                        }
                    }
                }
                return total
            }

            public fn len() -> Int {
                return self.count
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var list := DoublyLinkedList()
            list.pushBack(10)
            list.pushBack(20)
            list.pushFront(5)
            list.pushBack(30)
            println(list.len())
            println(list.sumForward())
            println(list.sumBackward())
            match list.popFront() {
                Some(v) => println(v)
                None => println(-1)
            }
            println(list.len())
            println(list.sumForward())
            println(list.sumBackward())
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "4\n65\n65\n5\n3\n60\n60\n")
    }

    // MARK: - 2. TreeNode Union & Parent Pointers + Match Auto-Deref

    func testTreeUnionMatchAutoDerefAndStructParentPointers() async throws {
        let source = """
        union TreeNode =
            | Empty
            | Node(
                value: Int,
                left: isolated ptr TreeNode,
                right: isolated ptr TreeNode
            )

        struct TreeCell {
            value: Int
            left: Optional<isolated ptr TreeCell>
            right: Optional<isolated ptr TreeCell>
            parent: Optional<isolated ptr TreeCell>
        }

        isolated object Tree {
            var unionRoot: ptr TreeNode
            var cellRoot: Optional<ptr TreeCell> := None

            public fn init() {
                self.unionRoot := Empty
                self.cellRoot := None
            }

            public mutating fn buildUnionSample() {
                let empty: ptr TreeNode := Empty
                let l: ptr TreeNode := Node(value: 10, left: empty, right: empty)
                let r: ptr TreeNode := Node(value: 20, left: empty, right: empty)
                self.unionRoot := Node(value: 5, left: l, right: r)
            }

            public mutating fn buildParentLinkedTree() {
                let l: ptr TreeCell := TreeCell(value: 10, left: None, right: None, parent: None)
                let r: ptr TreeCell := TreeCell(value: 20, left: None, right: None, parent: None)
                let root: ptr TreeCell := TreeCell(value: 5, left: Some(l), right: Some(r), parent: None)
                l.parent := Some(root)
                r.parent := Some(root)
                self.cellRoot := Some(root)
            }

            public fn sumUnion() -> Int {
                return sumSubtree(self.unionRoot)
            } where {
                fn sumSubtree(n: ptr TreeNode) -> Int {
                    match n {
                        Empty => { return 0 }
                        Node(v, left, right) => {
                            return v + sumSubtree(left) + sumSubtree(right)
                        }
                    }
                }
            }

            public fn sumAndVerifyParents() -> Int {
                return verifyCell(self.cellRoot, expectedParent: None)
            } where {
                fn verifyCell(opt: Optional<ptr TreeCell>, expectedParent: Optional<ptr TreeCell>) -> Int {
                    match opt {
                        None => { return 0 }
                        Some(cell) => {
                            let ok := match expectedParent {
                                None => cell.parent.isNone()
                                Some(_) => cell.parent == expectedParent
                            }
                            if not ok { return -9999 }
                            return cell.value + verifyCell(cell.left, expectedParent: Some(cell)) + verifyCell(cell.right, expectedParent: Some(cell))
                        }
                    }
                }
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var t := Tree()
            t.buildUnionSample()
            t.buildParentLinkedTree()
            println(t.sumUnion())
            println(t.sumAndVerifyParents())
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "35\n35\n")
    }

    // MARK: - 3. Generic Cyclic Graph<T> & In-Place Subscript/Local Mutation

    func testGenericCyclicGraphAndInPlaceMutation() async throws {
        let source = """
        struct GNode<T> {
            value: T
            edges: Array<isolated ptr GNode<T>>
        }

        isolated object Graph<T> {
            var nodes: Array<ptr GNode<T>> := []

            public fn init() {
                self.nodes := []
            }

            public mutating fn addNode(val: T) -> Int {
                let idx := self.nodes.count()
                let n: ptr GNode<T> := GNode<T>(value: val, edges: [])
                self.nodes.add(n)
                return idx
            }

            public mutating fn addEdge(from: Int, to: Int) {
                let target := self.nodes[to]
                self.nodes[from].edges.add(target)
            }

            public mutating fn setNodeVal(idx: Int, newVal: T) {
                let n := self.nodes[idx]
                n.value := newVal
            }

            public mutating fn setNodeValViaIndex(idx: Int, newVal: T) {
                self.nodes[idx].value := newVal
            }

            public fn sumCycle(startIdx: Int, steps: Int) -> Int {
                var cur := self.nodes[startIdx]
                var acc := 0
                var i := 0
                while i < steps {
                    acc := acc + 1
                    cur := cur.edges[0]
                    i := i + 1
                }
                return acc
            }

            public fn nodeVal(idx: Int) -> T {
                return self.nodes[idx].value
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var g := Graph<Int>()
            let a := g.addNode(10)
            let b := g.addNode(20)
            g.addEdge(a, b)
            g.addEdge(b, a)
            g.setNodeVal(a, 15)
            g.setNodeValViaIndex(b, 27)
            println(g.nodeVal(a))
            println(g.nodeVal(b))
            println(g.sumCycle(a, 6))
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "15\n27\n6\n")
    }

    // MARK: - 4. Bare `ptr` Scoping Rules

    func testBareMutPtrInsideIsolatedObjectIsError() async {
        let source = """
        struct Item { x: Int }
        isolated object Box {
            var p: mut ptr Item
        }
        fn main() -> Int { return 0 }
        """
        await assertThrowsCompileError(source, containing: "single mut ptr")
    }

    func testBarePtrInPublicMethodIsSinglePtrNotIsolatedPtr() async {
        let source = """
        struct Item { x: Int }
        isolated object Holder {
            var internalPtr: ptr Item

            public fn init() {
                self.internalPtr := Item(x: 1)
            }

            public fn leak() -> ptr Item {
                return self.internalPtr
            }
        }
        fn main() -> Int { return 0 }
        """
        await assertPointerError(source, code: .LP009)
    }

    func testIsolatedMutPtrOutsideIsolatedObjectIsSyntaxError() async {
        let source = """
        struct Bad { p: isolated mut ptr Int }
        fn main() -> Int { return 0 }
        """
        await assertThrowsCompileError(source)
    }

    func testExternalStructUsesBarePtrAsSinglePtr() async throws {
        let sourceReflect = """
        struct Node { x: Int }
        struct ExternalHelper { p: ptr Node }
        @sideEffects(IO)
        fn main() -> Int {
            let access := comptime reflect.pointerAccess(reflect.fields(ExternalHelper)[0].type())
            println(access)
            return 0
        }
        """
        let out = try await run(sourceReflect)
        XCTAssertEqual(out, "single\n")
    }

    func testWhereHelperInheritsIsolatedContextAndMutableCtx() async throws {
        let source = """
        struct Node { value: Int }

        isolated object Store {
            var head: ptr Node

            public fn init() {
                self.head := Node(value: 10)
            }

            public mutating fn updateViaWhere(v: Int) {
                setVal(self.head, v)
            } where {
                fn setVal(n: ptr Node, newVal: Int) {
                    n.value := newVal
                }
            }

            public fn read() -> Int {
                return readVal(self.head)
            } where {
                fn readVal(n: ptr Node) -> Int {
                    return n.value
                }
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var s := Store()
            s.updateViaWhere(42)
            println(s.read())
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "42\n")
    }

    // MARK: - 5. Language-Wide Optional<T>.take(), isSome/isNone & Wildcard Match

    func testOptionalTakeEverywhereWithExactDeinitCounts() async throws {
        let source = """
        var droppedCount: Int := 0

        struct Resource {
            id: Int
            deinit {
                droppedCount := droppedCount + 1
            }
        }

        struct Wrapper {
            opt: Optional<Resource>
        }

        object NormalHolder {
            public var opt: Optional<Resource>
        }

        fn takeFromLocalMutPtr(p: local mut ptr Optional<Resource>) -> Optional<Resource> {
            return p.take()
        }

        @sideEffects(IO, State)
        fn main() -> Int {
            // 1. Local Optional<Resource>
            var localOpt: Optional<Resource> := Some(Resource(id: 1))
            if localOpt.isSome() { println(101) }
            match localOpt {
                Some(_) => println(102)
                None => println(-1)
            }
            match localOpt.take() {
                Some(r) => {
                    println(r.id)
                }
                None => println(-1)
            }
            if localOpt.isNone() { println(103) }
            println(droppedCount)

            // 2. Struct field Optional<Resource>
            var w := Wrapper(opt: Some(Resource(id: 2)))
            match w.opt.take() {
                Some(r2) => println(r2.id)
                None => println(-1)
            }
            if w.opt.isNone() { println(201) }
            println(droppedCount)

            // 3. Normal object field + local mut ptr (wildcard match on rvalue take() drops immediately)
            var h := NormalHolder(opt: Some(Resource(id: 3)))
            match takeFromLocalMutPtr(mut h.opt) {
                Some(_) => println(302) // wildcard drops rvalue Resource without leak or double-drop
                None => println(-1)
            }
            if h.opt.isNone() { println(301) }
            println(droppedCount)

            // 4. Take from empty None does not drop anything
            let emptyAgain := h.opt.take()
            if emptyAgain.isNone() { println(401) }
            println(droppedCount)
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "101\n102\n1\n103\n1\n2\n201\n2\n302\n301\n3\n401\n3\n")
    }

    func testWildcardMatchAllowedButPayloadBindingRejectedOnAddressableNonCopyableOptional() async throws {
        // Payload binding rejected (LP011)
        let badSource = """
        struct Res {
            id: Int
            deinit {}
        }
        fn main() -> Int {
            var opt: Optional<Res> := Some(Res(id: 1))
            match opt {
                Some(r) => { return r.id }
                None => { return 0 }
            }
        }
        """
        await assertPointerError(badSource, code: .LP011)

        // Wildcard tag check allowed without moving or double-dropping
        let okSource = """
        @sideEffects(IO)
        fn main() -> Int {
            let opt: Optional<single mut ptr Int> := Some(42)
            match opt {
                Some(_) => println(1)
                None => println(0)
            }
            return 0
        }
        """
        let okOut = try await run(okSource)
        XCTAssertEqual(okOut, "1\n")
    }

    // MARK: - 6. Buffer Example with Single Ptr Release & Re-Insert

    func testIsolatedBufferReleaseAndReinsertSinglePtr() async throws {
        let source = """
        struct Sample {
            val: Float
        }

        isolated object Buffer {
            var data: Optional<single mut ptr Sample>
            var cursor: Int := 0

            public fn init(takes p: mut ptr Sample) {
                self.data := Some(takes p)
                self.cursor := 0
            }

            public mutating fn writeSample(v: Float) {
                match self.data.take() {
                    Some(p) => {
                        p.val := v
                        self.data := Some(takes p)
                        self.cursor := self.cursor + 1
                    }
                    None => {}
                }
            }

            public mutating fn release() -> mut ptr Sample {
                match self.data.take() {
                    Some(p) => { return p }
                    None => {
                        var fallback: single mut ptr Sample := Sample(val: -1.0)
                        return fallback
                    }
                }
            }

            public mutating fn putBack(takes p: mut ptr Sample) {
                self.data := Some(takes p)
            }

            public fn getCursor() -> Int {
                return self.cursor
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var raw: mut ptr Sample := Sample(val: 1.5)
            var buf := Buffer(takes raw)
            buf.writeSample(42.5)
            let released: mut ptr Sample := buf.release()
            println(released.val)
            released.val := 99.0
            buf.putBack(takes released)
            let finalPtr: mut ptr Sample := buf.release()
            println(finalPtr.val)
            println(buf.getCursor())
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "42.5\n99.0\n1\n")
    }

    // MARK: - 7. One-Way Absorption & Rejection Rules

    func testOneWayAbsorptionSuccess() async throws {
        let source = """
        struct Item {
            value: Int
        }

        struct ChainNode {
            item: isolated ptr Item
            next: Optional<isolated ptr ChainNode>
        }

        isolated object Chain {
            var head: Optional<ptr ChainNode> := None

            public mutating fn absorbHead(takes p: mut ptr Item) {
                let iso: ptr Item := takes p
                let wrapper: ptr ChainNode := ChainNode(item: iso, next: self.head)
                self.head := Some(wrapper)
            }

            public fn sumAll() -> Int {
                var sum := 0
                var cur := self.head
                while true {
                    match cur {
                        None => { return sum }
                        Some(n) => {
                            sum := sum + n.item.value
                            cur := n.next
                        }
                    }
                }
                return sum
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var a: mut ptr Item := Item(value: 70)
            var b: mut ptr Item := Item(value: 7)
            var c := Chain()
            c.absorbHead(takes a)
            c.absorbHead(takes b)
            println(c.sumAll())
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "77\n")
    }

    func testAbsorptionRequiresMutableSinglePtr() async {
        let source = """
        struct Node { value: Int }
        isolated object Chain {
            var head: Optional<ptr Node> := None
            public mutating fn absorb(takes p: single ptr Node) {
                let iso: ptr Node := takes p
                self.head := Some(iso)
            }
        }
        fn main() -> Int { return 0 }
        """
        await assertPointerError(source, code: .LP004)
    }

    func testIsolatedPtrCannotConvertBackToSingleOrMultiplePtr() async {
        let src1 = """
        struct Node { value: Int }
        isolated object Holder {
            var n: ptr Node
            public fn init() { self.n := Node(value: 1) }
            public fn tryOut() -> single ptr Node {
                let cur := self.n
                let p: single ptr Node := cur
                return p
            }
        }
        fn main() -> Int { return 0 }
        """
        await assertPointerError(src1, code: .LP009)

        let srcTakes = """
        struct Node { value: Int }
        isolated object Holder {
            var n: ptr Node
            public fn init() { self.n := Node(value: 1) }
            public fn tryOut() -> single ptr Node {
                let p: single ptr Node := takes self.n
                return p
            }
        }
        fn main() -> Int { return 0 }
        """
        await assertPointerError(srcTakes, code: .LP010)

        let src2 = """
        struct Node { value: Int }
        isolated object Holder {
            var n: ptr Node
            public fn init() { self.n := Node(value: 1) }
            public fn tryMultiple() {
                let m: multiple ptr Node := self.n as multiple ptr Node
            }
        }
        fn main() -> Int { return 0 }
        """
        await assertThrowsCompileError(src2)
    }

    func testIsolatedPtrPointeeCannotContainDeinitOrSinglePtr() async {
        let srcDeinit = """
        struct Bad {
            x: Int
            deinit {}
        }
        struct Node {
            b: Bad
            next: Optional<isolated ptr Node>
        }
        isolated object Holder {
            var n: Optional<ptr Node> := None
        }
        fn main() -> Int { return 0 }
        """
        await assertThrowsCompileError(srcDeinit, containing: "deinit")

        let srcSingle = """
        struct Bad { p: single ptr Int }
        isolated object Holder {
            var b: Optional<ptr Bad> := None
        }
        fn main() -> Int { return 0 }
        """
        await assertThrowsCompileError(srcSingle, containing: "isolated ptr")
    }

    // MARK: - 8. Confinement & Isolation Errors

    func testConfinementRejections() async {
        // Public/private fields forbidden in isolated object
        await assertThrowsCompileError("""
        isolated object Bad { public var x: Int := 0 }
        fn main() -> Int { return 0 }
        """, containing: "field")

        await assertThrowsCompileError("""
        isolated object Bad { private var x: Int := 0 }
        fn main() -> Int { return 0 }
        """, containing: "field")

        // Isolated ptr in public method signature rejected
        await assertThrowsCompileError("""
        struct Node {
            v: Int
            next: Optional<isolated ptr Node>
        }
        isolated object G {
            public fn bad(n: isolated ptr Node) -> Int { return 0 }
        }
        fn main() -> Int { return 0 }
        """, containing: "isolated ptr")

        // Confined struct returned from public method rejected
        await assertThrowsCompileError("""
        struct Node {
            v: Int
            next: Optional<isolated ptr Node>
        }
        isolated object G {
            var n: ptr Node := Node(v: 1, next: None)
            public fn leak() -> Node { return Node(v: 0, next: None) }
        }
        fn main() -> Int { return 0 }
        """, containing: "isolated ptr")

        // Isolated ptr outside isolated object (global, normal object, free fn) rejected
        await assertThrowsCompileError("""
        struct Node { v: Int }
        var g: Optional<isolated ptr Node> := None
        fn main() -> Int { return 0 }
        """, containing: "isolated ptr")

        await assertThrowsCompileError("""
        struct Node { v: Int }
        object Normal { var n: Optional<isolated ptr Node> := None }
        fn main() -> Int { return 0 }
        """, containing: "isolated ptr")

        await assertThrowsCompileError("""
        struct Node { v: Int }
        fn bad(x: isolated ptr Node) -> Int { return 0 }
        fn main() -> Int { return 0 }
        """, containing: "isolated ptr")

        // Mutating through isolated ptr in non-mutating fn rejected
        await assertThrowsCompileError("""
        struct Node { v: Int }
        isolated object G {
            var n: ptr Node := Node(v: 1)
            public fn mutateIllegal() {
                self.n.v := 2
            }
        }
        fn main() -> Int { return 0 }
        """, containing: "mutating")

        // Cross-instance private method call with confined parameter rejected
        await assertThrowsCompileError("""
        struct Node { v: Int }
        isolated object G {
            var n: ptr Node := Node(v: 1)
            private mutating fn link(otherNode: ptr Node) {
                self.n := otherNode
            }
            public mutating fn wire(other: local mut ptr G) {
                other.link(self.n)
            }
        }
        fn main() -> Int { return 0 }
        """, containing: "self")

        // Isolated object inside multiple ptr (LP013) & copying isolated object (LP011)
        await assertPointerError("""
        isolated object G { var x: Int := 1 }
        fn main() -> Int {
            let p: multiple ptr G := G()
            return 0
        }
        """, code: .LP013)

        await assertPointerError("""
        isolated object G { var x: Int := 1 }
        fn main() -> Int {
            let a := G()
            let b := a
            return 0
        }
        """, code: .LP011)

        // Built-in == on isolated object rejected
        await assertThrowsCompileError("""
        isolated object G { var x: Int := 1 }
        fn main() -> Int {
            let a := G()
            let b := G()
            if a == b { return 1 }
            return 0
        }
        """)

        // Direct print on isolated object rejected (via LP011 or validatePrintableType)
        await assertThrowsCompileError("""
        isolated object G { var x: Int := 1 }
        @sideEffects(IO)
        fn main() -> Int {
            let a := G()
            println(a)
            return 0
        }
        """)

        // Synchronized object containing isolated object rejected
        await assertThrowsCompileError("""
        isolated object Inner { var x: Int := 1 }
        @sideEffects(none)
        synchronized object Outer { var i: Inner := Inner() }
        fn main() -> Int { return 0 }
        """, containing: "isolated object")

        // Comptime construction of isolated object rejected
        await assertThrowsCompileError("""
        isolated object G { var x: Int := 1 }
        fn main() -> Int {
            comptime {
                let g := G()
            }
            return 0
        }
        """)

        // LiThreads cannot launch with isolated object
        await assertThrowsCompileError("""
        isolated object G { var x: Int := 1 }
        fn worker(takes g: single ptr G) -> Int { return 1 }
        @sideEffects(IO)
        fn main() -> Int {
            let g: single ptr G := G()
            let h := std.threads.launch(invocation worker(takes g))
            return std.threads.join(takes h)
        }
        """, containing: "isolated object")
    }

    // MARK: - 9. Reflection (reflect.isIsolated & reflect.pointerAccess)

    func testReflectionOnIsolatedObjectAndPointer() async throws {
        let source = """
        struct Node { v: Int }
        isolated object Graph {
            var root: ptr Node
            public fn init() { self.root := Node(v: 1) }
        }
        object Normal { var x: Int := 1 }

        @sideEffects(IO)
        fn main() -> Int {
            let isoG := comptime reflect.isIsolated(Graph)
            let isoN := comptime reflect.isIsolated(Normal)
            let ptrAcc := comptime reflect.pointerAccess(reflect.fields(Graph)[0].type())
            println(isoG)
            println(isoN)
            println(ptrAcc)
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "true\nfalse\nisolated\n")
    }

    // MARK: - 10. Nested Isolated Objects, deinit, Operators, & Per-Region GC

    func testNestedIsolatedObjectsAndDeinit() async throws {
        let source = """
        var logSum: Int := 0

        struct InnerNode {
            v: Int
            next: Optional<isolated ptr InnerNode>
        }

        @sideEffects(State)
        isolated object Inner {
            var head: Optional<ptr InnerNode> := None
            var tag: Int

            public fn init(tag: Int) {
                self.head := None
                self.tag := tag
            }

            public mutating fn setVal(v: Int) {
                let n: ptr InnerNode := InnerNode(v: v, next: None)
                n.next := Some(n) // self-cycle!
                self.head := Some(n)
            }

            public fn getVal() -> Int {
                match self.head {
                    Some(n) => { return n.v }
                    None => { return 0 }
                }
            }

            @sideEffects(State)
            deinit {
                match self.head {
                    Some(n) => { logSum := logSum + self.tag + n.v }
                    None => { logSum := logSum + self.tag }
                }
            }
        }

        @sideEffects(State)
        isolated object Outer {
            var inner: Inner
            var weight: Int

            public fn init(w: Int) {
                self.inner := Inner(10)
                self.weight := w
            }

            public mutating fn updateInner(v: Int) {
                self.inner.setVal(v)
            }

            public fn total() -> Int {
                return self.inner.getVal() + self.weight
            }

            @sideEffects(State)
            deinit {
                logSum := logSum + self.weight
            }
        }

        @sideEffects(IO, State)
        fn main() -> Int {
            var o := Outer(5)
            o.updateInner(30)
            println(o.total() + 7)
            return 0
        }
        """
        // Wait: deinit runs at end of main; let's verify via an inner block or wrapper function!
        let wrapped = """
        \(source.replacingOccurrences(of: """
        @sideEffects(IO, State)
        fn main() -> Int {
            var o := Outer(5)
            o.updateInner(30)
            println(o.total() + 7)
            return 0
        }
        """, with: """
        @sideEffects(IO, State)
        fn useOuter() {
            var o := Outer(5)
            o.updateInner(30)
            println(o.total() + 7)
        }

        @sideEffects(IO, State)
        fn main() -> Int {
            useOuter()
            println(logSum)
            return 0
        }
        """))
        """
        let output = try await run(wrapped)
        XCTAssertEqual(output, "42\n45\n")
    }

    func testPerRegionGarbageCollectionCollectsUnreachableCycles() async throws {
        let source = """
        struct CycleNode {
            id: Int
            partner: Optional<isolated ptr CycleNode>
        }

        isolated object Churner {
            var current: Optional<ptr CycleNode> := None

            public fn init() {
                self.current := None
            }

            public mutating fn churnCycles(iterations: Int) -> Int {
                var i := 0
                while i < iterations {
                    let a: ptr CycleNode := CycleNode(id: i, partner: None)
                    let b: ptr CycleNode := CycleNode(id: i + 1, partner: Some(a))
                    a.partner := Some(b)
                    self.current := Some(a)
                    i := i + 1
                }
                match self.current {
                    Some(n) => { return n.id }
                    None => { return -1 }
                }
            }
        }

        @sideEffects(IO)
        fn main() -> Int {
            var c := Churner()
            println(c.churnCycles(1000))
            return 0
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "999\n")

        // Verify VMRegionHeap GC actually sweeps unreachable cyclic slots
        let heap = VMRegionHeap()
        var lastSlot: VMRegionSlotRef? = nil
        for i in 0..<600 {
            let a = heap.alloc(.int64(Int64(i)))
            let b = heap.alloc(.pointer(kind: .isolated, target: .regionSlot(a)))
            a.value = .pointer(kind: .isolated, target: .regionSlot(b))
            lastSlot = a
        }
        XCTAssertEqual(heap.liveSlotCount, 1200)
        // Sweep keeping only the latest 2-node cycle (lastSlot + its partner)
        var visited = Set<ObjectIdentifier>()
        if let root = lastSlot {
            visited.insert(ObjectIdentifier(root))
            if case .pointer(_, .regionSlot(let partner)) = root.value {
                visited.insert(ObjectIdentifier(partner))
            }
        }
        heap.sweep(keeping: visited)
        XCTAssertEqual(heap.liveSlotCount, 2)
        heap.dispose()
        XCTAssertTrue(heap.isDisposed)
        XCTAssertEqual(heap.liveSlotCount, 0)
        XCTAssertFalse(lastSlot?.isAlive ?? true)
    }
}
