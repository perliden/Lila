import XCTest
@testable import LilaCompiler

final class LilaTupleTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        matching predicate: (LilaCompileError) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            XCTAssertTrue(predicate(compileError), "Unexpected compile error: \(compileError)", file: file, line: line)
        }
    }

    private func assertParseError(
        _ source: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try parseLila(source: source), file: file, line: line) { error in
            guard let parseError = error as? LilaParseError else {
                XCTFail("Expected LilaParseError, got \(error)", file: file, line: line)
                return
            }
            XCTAssertTrue(
                parseError.message.contains(substring),
                "Expected parse error containing '\(substring)', got '\(parseError.message)'",
                file: file,
                line: line
            )
            XCTAssertNotNil(parseError.span, file: file, line: line)
        }
    }

    // MARK: - Accept Matrix

    func testTupleLiteralsAccessEqualityFormattingAndExpectedTypes() async throws {
        let source = """
        fn makeOpt(take p: single mut ptr Box) -> (Optional<single const ptr Box>, Int) {
            return (Some(take p), 1)
        }
        struct Box { v: Int }
        fn main() {
            let nested := ((1, 2), 3)
            println(nested.0.1)
            let p: (Int32, Float32) := (1, 2.5)
            println(p.0)
            let q := (1, 2.5)
            println(q.0)
            println(q.1)
            let pair := (1, "hi")
            println(pair)
            println(pair == (1, "hi"))
            println(pair != (2, "no"))
            Debug.println(pair)
            let b: single mut ptr Box := Box(v: 7)
            let (o, n) := makeOpt(take b)
            match o {
                Some(x) => { println(x.v) }
                None => {}
            }
            println(n)
        }
        """
        let captured = try await LilaRunner.runAndCaptureIO(source: source)
        XCTAssertEqual(
            captured.stdout,
            "2\n1\n1\n2.5\n(1, hi)\ntrue\ntrue\n7\n1\n"
        )
        XCTAssertEqual(captured.stderr, "(1, hi)\n")
    }

    func testDestructuringOwnershipCleanupAndFileScopeVisibility() async throws {
        let source = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(IO.Console, Blocking)
        fn makePair() -> (Res, Res) {
            return (Res(id: 1), Res(id: 2))
        }
        public let (A, B) := (1, "hi")
        fileprivate let (var c, d) := (0, 2)
        @sideEffects(Globals)
        fn bump() { c := c + 1 }
        @sideEffects(Globals, IO.Console, Blocking)
        fn main() {
            {
                let (_, x) := makePair()
                println(x.id)
            }
            println("--")
            {
                let (_, x, _) := (Res(id: 10), Res(id: 20), Res(id: 30))
                println(x.id)
            }
            let (var v, w): (Int, String) := (A, B)
            v := v + 10
            println(v)
            println(w)
            println(c)
            println(d)
            bump()
            println(c)
            let ((n1, n2), n3) := ((1, 2), 3)
            println(n1 + n2 + n3)
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "1\n2\n2\n--\n30\n10\n20\n20\n11\nhi\n0\n2\n1\n6\n")
    }

    func testForDestructuringAndStdlibSplitAt() async throws {
        let source = """
        struct Cell { v: Int }
        fn readSplit() {
            var arr: Array<Int> := [1, 2, 3, 4]
            let (left, right) := arr.splitAt(2)
            println(left.count())
            println(right.get(0))
        }
        fn main() {
            readSplit()
            let pairs: Array<(Int, Int)> := [(1, 2), (3, 4)]
            for (a, b) in pairs {
                println(a + b)
            }
            for view (a, b) in pairs {
                println(a * b)
            }
            for (a, b) in pairs.iter() {
                println(a - b)
            }
            var marr: Array<(Cell, Int)> := [(Cell(v: 1), 5), (Cell(v: 2), 6)]
            for mut (cell, n) in marr {
                cell.v := cell.v + 10
            }
            for (cell, n) in marr {
                println(cell.v)
            }
            var arr: Array<Int> := [10, 20, 30, 40, 50, 60]
            {
                let (var left, var right) := arr.splitAtMut(3)
                left.set(0, 99)
                right.set(1, 88)
                let (var a, var b) := left.splitAtMut(1)
                a.set(0, 7)
                println(a.get(0))
                println(b.count())
                println(right.get(1))
            }
            println(arr.get(0))
            println(arr.get(4))
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "2\n3\n3\n7\n2\n12\n-1\n-1\n11\n12\n7\n2\n88\n7\n88\n")
    }

    func testTupleMatchPatternsExhaustivenessAndPayloadModes() async throws {
        let source = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(Pure)
        fn classify(a: Optional<Int>, b: Optional<Int>) -> Int {
            match (a, b) {
                (Some(x), Some(y)) => return x + y
                (Some(x), None) => return x
                (None, _) => return 0
            }
        }
        @sideEffects(Pure)
        fn get(ok: Bool) -> Result<(Int, String), String> {
            if ok { return Ok((7, "hi")) }
            return Err("bad")
        }
        @sideEffects(IO.Console, Blocking)
        fn makeRes() -> (Res, Int) {
            return (Res(id: 5), 2)
        }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            println(classify(Some(2), Some(3)))
            match get(true) {
                Ok((a, b)) => { println(a); println(b) }
                Err(e) => { println(e) }
            }
            let pair := (Res(id: 1), 2)
            match pair {
                (r, 2) if r.id == 1 => { println(r.id) }
                _ => {}
            }
            match makeRes() {
                (r, 2) => { println(r.id) }
                _ => {}
            }
            println("--")
            match (Res(id: 10), Res(id: 20)) {
                (_, r) => { println(r.id) }
            }
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "5\n7\nhi\n1\n5\n5\n--\n10\n20\n20\n1\n")
    }

    func testTuplePointersSyncLinkAndShallowMutability() async throws {
        let source = """
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        struct Box { v: Int }
        fn main() {
            let p: single mut ptr (Int, String) := (1, "hi")
            p.0 := 9
            println(p.0)
            println(p.1)
            let q: multiple const ptr (Int, String) := take p
            println(q.0)
            let c := Counter()
            let s: (sync const ptr Counter, Int) := (c, 2)
            println(s.1)
            let box: single mut ptr Box := Box(v: 3)
            let pair := (take box, 4)
            pair.0.v := 8
            println(pair.0.v)
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "9\nhi\n9\n2\n8\n")
    }

    func testTupleLinkFieldReadAndMutation() async throws {
        let source = """
        isolated object Bag {
            var pair: Optional<(link Leaf, Int)>
            public fn init() {
                let leaf: link Leaf := Leaf(value: 7)
                self.pair := Some((leaf, 3))
            }
            public fn total() -> Int {
                match self.pair {
                    Some((leaf, n)) => { return leaf.value + n }
                    None => { return 0 }
                }
            }
            public mutating fn bump() {
                match self.pair {
                    Some((leaf, _)) => { leaf.value := leaf.value + 1 }
                    None => {}
                }
            }
        } where {
            struct Leaf { value: Int }
        }
        fn main() {
            var bag := Bag()
            println(bag.total())
            bag.bump()
            println(bag.total())
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "10\n11\n")
    }

    func testTupleReflectionComptimeAndThreads() async throws {
        let source = """
        open std.threads
        struct Box { v: Int }
        @sideEffects(Pure) fn make() -> (Int, single mut ptr Box) {
            return (42, Box(v: 7))
        }
        comptime {
            if reflect.name((Int, String)) != "(Int64, String)" { compileError("name") }
            if reflect.kind((Int, String)) != "tuple" { compileError("kind") }
            if not reflect.isTuple((Int, String)) { compileError("isTuple") }
            if reflect.tupleArity((Int, String)) != 2 { compileError("arity") }
            if reflect.name(reflect.tupleElement((Int, String), 1)) != "String" { compileError("element") }
            let rt := reflect.typeOf((Int, String))
            if not reflect.isTuple(rt) or reflect.tupleArity(rt) != 2 { compileError("handle") }
            if reflect.name(reflect.tupleElement(rt, 0)) != "Int64" { compileError("handle element") }
            if reflect.isEscapable((local Slice<Int>, Int)) or not reflect.isLocal((local Slice<Int>, Int)) {
                compileError("local tuple escapability")
            }
            if not reflect.isNoDeinit((local Slice<Int>, Int)) or not reflect.isCopyable((local Slice<Int>, Int)) {
                compileError("local Slice tuple should be NoDeinit and Copyable")
            }
            if reflect.isFrozen((local Slice<Int>, Int)) {
                compileError("local tuple cannot be Frozen")
            }
            if not reflect.isNoDeinit((Int, String)) or not reflect.isCopyable((Int, String)) or not reflect.isEscapable((Int, String)) or not reflect.isFrozen((Int, String)) {
                compileError("frozen tuple")
            }
            let p := (1, "hi")
            let (a, b) := p
            if a != 1 or b != "hi" { compileError("comptime tuple") }
        }
        fn main() {
            let h := std.threads.launch(invocation make())
            let (a, b) := std.threads.join(take h)
            println(a)
            println(b.v)
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "42\n7\n")
    }

    func testTuplePointerLiteralsWithinLiteralExclusivity() async throws {
        let source = """
        fn main() {
            var a: Array<Int> := [1, 2]
            var b: Array<Int> := [3, 4]
            {
                let reads := (a.at(0), a.at(1))
                println(reads.0)
                println(reads.1)
            }
            {
                let _ := (a.atMut(0), b.atMut(0))
            }
            println(a.get(0))
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "1\n2\n1\n")
    }

    // MARK: - Reject Matrix

    func testTupleParseDiagnostics() async {
        await assertParseError("fn main() { let x: () := () }", containing: "0-tuples do not exist")
        await assertParseError("fn main() { let x: (Int,) := 1 }", containing: "1-tuples do not exist")
        await assertParseError("fn main() { let x := (1,) }", containing: "1-tuples do not exist")
        await assertParseError("fn main() { var (a, b) := (1, 2) }", containing: "var (a, b)")
        await assertParseError("fn main() { for (a, b) in 1..5 { } }", containing: "scalar range")
        await assertParseError("fn main() { for var (a, b) in [1] { } }", containing: "for var")
        await assertParseError("fn main() { var a := 1; var b := 2; (a, b) := (b, a) }", containing: "destructuring reassignment")
        await assertParseError("fn f((a, b): (Int, String)) {}\nfn main() {}", containing: "expected parameter name")
        await assertParseError("fn main() { let p := (1, 2); println(p.1e2) }", containing: "tuple indices")
    }

    func testTupleRejectSemantics() async {
        await assertCompileError("fn main() { let x: local (Int, String) := (1, \"a\") }") {
            if case .pointerError(let msg) = $0.kind { return msg.contains("local") }
            return false
        }
        await assertCompileError("public let (var a, b) := (1, 2)\nfn main() {}") {
            if case .pointerError(let msg) = $0.kind { return msg.contains("mutable") }
            return false
        }
        await assertCompileError("""
        fn makeHandle() -> single mut ptr Int = 1
        public let (a, b) := (makeHandle(), 2)
        fn main() {}
        """) {
            if case .pointerError(let msg) = $0.kind { return msg.contains("Frozen") }
            return false
        }
        await assertCompileError("""
        struct Res { id: Int, deinit {} }
        fn main() {
            let pair := (Res(id: 1), Res(id: 2))
            let (a, b) := pair
        }
        """) {
            if case .pointerError = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        struct Res { id: Int, deinit {} }
        fn main() {
            match (Res(id: 1), 2) {
                (r, 2) if r.id == 1 => {}
                _ => {}
            }
        }
        """) {
            if case .pointerError(let msg) = $0.kind { return msg.contains("guard") }
            return false
        }
        await assertCompileError("""
        fn main() {
            let p := (1, 2)
            match p {
                (var a, b) => {}
            }
        }
        """) {
            if case .pointerError(let msg) = $0.kind { return msg.contains("read-only") }
            return false
        }
        await assertCompileError("""
        fn main() {
            match (1, 2) {
                (0, _) => {}
                (1, 2) => {}
            }
        }
        """) {
            if case .nonExhaustiveMatch = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        fn main() {
            match (1, 2) {
                (a, b) => {}
                (1, 2) => {}
            }
        }
        """) {
            if case .unreachableMatchArm = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3]
            let _ := (arr.atMut(0), arr.atMut(1))
        }
        """) {
            if case .pointerError = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2, 3]
            let _ := (arr.at(0), arr.atMut(0))
        }
        """) {
            if case .pointerError = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2]
            var t := (arr.at(0), 1)
            let m: mut (view Int, Int) := mut t
            {
                var localArr: Array<Int> := [5]
                let lv := localArr.at(0)
                m.0 := lv
            }
        }
        """) {
            if case .pointerError(let msg) = $0.kind { return msg.contains("shorter lifetime") }
            return false
        }
        await assertCompileError("""
        fn main() {
            var arr: Array<Int> := [1, 2]
            let (var v, x) := (arr.at(0), 1)
        }
        """) {
            if case .pointerError(let msg) = $0.kind { return msg.contains("not 'var'") }
            return false
        }
        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object C { isolated var v: Int := 0 }
        fn main() {
            let c := C()
            let p: (sync mut ptr C, Int) := (c, 1)
            let q: (sync const ptr C, Int) := p
        }
        """) {
            if case .typeMismatch = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        @sideEffects(Contained)
        synchronized object C { isolated var v: Int := 0 }
        struct Holder { t: (sync mut ptr C, Int) }
        fn main() {}
        """) {
            if case .pointerError(let msg) = $0.kind { return msg.contains("sync mut ptr C") }
            return false
        }
        await assertCompileError("""
        fn main() {
            let p: (single mut ptr Int, Int) := (1, 2)
            println(p == p)
        }
        """) {
            if case .pointerError = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        fn needEq<T: Equatable>(x: T) -> Bool = x == x
        fn main() {
            let _ := needEq((1, 2))
        }
        """) {
            if case .constraintNotSatisfied = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        fn main() {
            var arr: Array<(Int, Int)> := [(1, 2)]
            for view (var a, b) in arr {}
        }
        """) {
            if case .pointerError = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        comptime {
            let _ := reflect.tupleArity(Int)
        }
        fn main() {}
        """) {
            if case .comptimeError = $0.kind { return true }
            return false
        }
        await assertCompileError("""
        comptime {
            let _ := reflect.tupleElement((Int, String), 2)
        }
        fn main() {}
        """) {
            if case .comptimeError = $0.kind { return true }
            return false
        }
    }
}
