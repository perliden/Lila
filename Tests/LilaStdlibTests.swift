import XCTest
@testable import LilaCompiler

final class LilaStdlibTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    private func assertRuntimeError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaRuntimeError) -> Void
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let runtimeError = error as? LilaRuntimeError else {
                XCTFail("expected LilaRuntimeError, got \(error)", file: file, line: line)
                return
            }
            check(runtimeError)
        }
    }

    // MARK: - Collections Module & Qualified Access

    func testCollectionsOpenAndQualifiedAccess() async throws {
        let withOpen = """
        open std.collections
        open std.collections

        func main() {
            var a: Array<Int> := [1, 2, 3]
            let f: FixedArray<Int, 2> := [4, 5]
            println(a.count())
            println(f.count())
        }
        """
        try await assertEqualAsync(try await run(withOpen), "3\n2\n")

        let qualifiedWithoutOpen = """
        func main() {
            var a: std.collections.Array<Int> := [10, 20]
            let f: std.collections.FixedArray<Int, 2> := [30, 40]
            let b := std.collections.Array<Int>()
            println(a[1])
            println(f[0])
            println(b.count())
        }
        """
        try await assertEqualAsync(try await run(qualifiedWithoutOpen), "20\n30\n0\n")
    }

    func testCollectionsRequireOpenOrQualification() async throws {
        // Array and FixedArray are implicitly available via std.prelude
        let preludeWorks = """
        func main() {
            var a: Array<Int> := [1, 2]
            var b := [3, 4]
            var f: FixedArray<Int, 2> := [5, 6]
            println(a.count() + b.count() + f.count())
        }
        """
        try await assertEqualAsync(try await run(preludeWorks), "6\n")

        // Non-prelude stdlib symbols (Map, sqrt) still require open or qualification
        await assertCompileError("""
        func main() {
            var m := Map<String, Int>()
        }
        """) { err in
            XCTAssertEqual(err, .undefinedFunction("Map"))
        }

        await assertCompileError("""
        func main() {
            let x := sqrt(4.0)
        }
        """) { err in
            XCTAssertEqual(err, .undefinedFunction("sqrt"))
        }

        // User-defined symbol cleanly shadows std.prelude
        let userShadow = """
        struct Array { tag: Int }
        func main() {
            let a := Array(tag: 42)
            println(a.tag)
        }
        """
        try await assertEqualAsync(try await run(userShadow), "42\n")
    }

    func testMissingModuleAndBlockScopedOpen() async throws {
        await assertCompileError("""
        open NonExistentModule
        func main() {}
        """) { err in
            XCTAssertEqual(err, .invalidOpenPath("NonExistentModule"))
        }

        let blockOpen = """
        func main() {
            open std.collections
            var a := [10, 20]
            println(a[1])
        }
        """
        try await assertEqualAsync(try await run(blockOpen), "20\n")
    }

    func testInteractiveREPLWithOpenCollectionsAndReflection() async throws {
        let env = LilaEnvironment()
        let r1 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "struct Pt { x: Int, y: Int }",
            environment: env
        )
        XCTAssertEqual(r1.output, "")

        // Reflection and std.prelude Array work immediately, while Map requires `open std.collections` or qualification.
        let r2 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "comptime reflect.fields(Pt).count()",
            environment: env
        )
        XCTAssertEqual(r2.output, "2\n")

        await assertThrowsAsync(try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "var bad: Map<String, Int> := Map<String, Int>()",
            environment: env
        ))

        let rQualified = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "var q: std.collections.Array<Int> := [1, 2]; q.count()",
            environment: env
        )
        XCTAssertEqual(rQualified.output, "2\n")

        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "open std.collections",
            environment: env
        )
        let r3 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "var nums: Array<Int> := [10, 20]; nums.add(30); nums",
            environment: env
        )
        XCTAssertEqual(r3.output, "[10, 20, 30]\n")
    }

    // MARK: - FixedArray<T, N>

    func testFixedArrayBasicsIndexingIterationAndValueSemantics() async throws {
        let source = """
        open std.collections

        struct Point { x: Int, y: Int }

        func mutateCopy(f: FixedArray<Int, 3>) -> Int {
            f[0] := 999
            return f[0]
        }

        func main() {
            var numbers: FixedArray<Int, 4> := [10, 20, 30, 40]
            println(numbers.count())
            println(numbers.isEmpty())
            println(numbers[0])
            numbers[1] := 25
            println(numbers)

            var sum := 0
            for x in numbers {
                sum := sum + x
            }
            println(sum)

            var a: FixedArray<Int, 3> := [1, 2, 3]
            var b := a
            b[0] := 100
            println(a[0])
            println(b[0])
            println(mutateCopy(a))
            println(a[0])

            let emptyFixed: FixedArray<Int, 0> := []
            println(emptyFixed.count())
            println(emptyFixed.isEmpty())

            var pts: FixedArray<Point, 2> := [Point(1, 2), Point(3, 4)]
            println(pts[1].y)

            let same: FixedArray<Int, 4> := [10, 25, 30, 40]
            println(numbers == same)
            println(numbers != same)
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "4\nfalse\n10\n[10, 25, 30, 40]\n105\n1\n100\n999\n1\n0\ntrue\n4\ntrue\nfalse\n"
        )
    }

    func testFixedArrayErrorsAndBounds() async throws {
        await assertCompileError("""
        open std.collections
        func main() {
            let bad: FixedArray<Int, 3> := [1, 2]
        }
        """) { err in
            guard case .invalidArrayLiteral = err else {
                XCTFail("expected invalidArrayLiteral, got \(err)")
                return
            }
        }

        await assertCompileError("""
        open std.collections
        func main() {
            let bad: FixedArray<Int, -1> := []
        }
        """) { err in
            guard case .invalidArrayLiteral = err else {
                XCTFail("expected invalidArrayLiteral, got \(err)")
                return
            }
        }

        await assertCompileError("""
        open std.collections
        func takeNeg(x: FixedArray<Int, -2>) {}
        func main() {}
        """) { err in
            guard case .comptimeError = err else {
                XCTFail("expected comptimeError for negative FixedArray size, got \(err)")
                return
            }
        }

        await assertCompileError("""
        open std.collections
        func main() {
            let f: FixedArray<Int, 2> := [1, 2]
            f[0] := 9
        }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("f"))
        }

        await assertRuntimeError("""
        open std.collections
        func main() {
            let f: FixedArray<Int, 2> := [1, 2]
            println(f[2])
        }
        """) { err in
            guard case .trap = err else {
                XCTFail("expected trap, got \(err)")
                return
            }
        }
    }

    // MARK: - Array<T>

    func testArrayAPILabeledArgsGrowthAndValueSemantics() async throws {
        let source = """
        open std.collections

        func mutateArg(arr: Array<Int>) -> Int {
            arr.add(99)
            return arr.count()
        }

        func main() {
            var numbers: Array<Int> := [10, 20, 30]
            numbers.add(40)
            println(numbers.count())
            println(numbers[0])
            println(numbers[3])

            let removed := numbers.remove(at: 1)
            println(removed)
            println(numbers)

            numbers[1] := 35
            println(numbers[1])

            numbers.clear()
            println(numbers.count())
            println(numbers.isEmpty())

            var grown := Array<Int>()
            for i in 1..6 {
                grown.add(value: i * 10)
            }
            println(grown.count())
            println(grown.capacity() >= 6)
            println(grown)

            var copy := grown
            copy[0] := 999
            println(grown[0])
            println(copy[0])
            println(mutateArg(grown))
            println(grown.count())
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "4\n10\n40\n20\n[10, 30, 40]\n35\n0\ntrue\n6\ntrue\n[10, 20, 30, 40, 50, 60]\n10\n999\n7\n6\n"
        )
    }

    func testArrayIterationBreakContinueAndComplexElementTypes() async throws {
        let source = """
        open std.collections

        struct Item { name: String, weight: Int32 }

        object Box {
            public let id: Int
            public func init(id: Int) {
                self.id := id
            }
        }

        union Tag = | Empty | Code(n: Int)

        func addOne(x: Int) -> Int { return x + 1 }
        func double(x: Int) -> Int { return x * 2 }

        func main() {
            var sum := 0
            for x in [1, 2, 3, 4, 5, 6] {
                if x == 2 { continue }
                if x == 5 { break }
                sum := sum + x
            }
            println(sum)

            var empty: Array<Int> := []
            for _ in empty {
                println("unreachable")
            }

            let items := [Item(name: "a", weight: 1), Item(name: "b", weight: 2)]
            for it in items {
                println(it.name)
            }

            let boxes := [Box(10), Box(20)]
            println(boxes[1].id)

            let tags: Array<Tag> := [Empty, Code(7)]
            match tags[1] {
                Empty => { println(0) }
                Code(n) => { println(n) }
            }

            var nested: Array<Array<Int>> := [[1, 2], [3, 4]]
            println(nested[1][0])

            let fns: Array<(Int) -> Int> := [addOne, double]
            println(fns[0](10))
            println(fns[1](10))

            // Logical equality ignores capacity differences
            var lit: Array<Int> := [10, 20]
            var built := Array<Int>()
            built.add(10)
            built.add(20)
            println(lit == built)
            println(lit.capacity() == built.capacity())
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "8\na\nb\n20\n7\n3\n11\n20\ntrue\nfalse\n"
        )
    }

    func testArrayErrorsAndBounds() async throws {
        await assertCompileError("""
        open std.collections
        func main() {
            let bad := []
        }
        """) { err in
            guard case .invalidArrayLiteral = err else {
                XCTFail("expected invalidArrayLiteral, got \(err)")
                return
            }
        }

        await assertCompileError("""
        open std.collections
        func main() {
            let a := [1, 2]
            a.add(3)
        }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("a"))
        }

        await assertCompileError("""
        open std.collections
        func main() {
            var a := [1, 2]
            a.remove(wrongLabel: 0)
        }
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "at", actual: "wrongLabel"))
        }

        await assertCompileError("""
        open std.collections
        func id(x: Int) -> Int { return x }
        func main() {
            let a := [id]
            let b := [id]
            let eq := a == b
        }
        """) { err in
            guard case .typeMismatch = err else {
                XCTFail("expected typeMismatch for function array equality, got \(err)")
                return
            }
        }

        await assertRuntimeError("""
        open std.collections
        func main() {
            var a := [10]
            a.remove(at: 1)
        }
        """) { err in
            guard case .trap = err else {
                XCTFail("expected trap, got \(err)")
                return
            }
        }
    }

    // MARK: - Comptime Arrays & Reflection Integration

    func testComptimeArraysAndReflectionReturningArrays() async throws {
        let source = """
        open std.collections

        struct User {
            id: Int
            name: String
            active: Bool
        }

        comptime func getFieldNames<T>() -> Array<String> {
            var names: Array<String> := []
            for f in reflect.fields(T) {
                names.add(f.name())
            }
            return names
        }

        comptime func buildFibonacci(count: Int) -> Array<Int> {
            var arr: Array<Int> := []
            var a := 0
            var b := 1
            var i := 0
            while i < count {
                arr.add(a)
                let next := a + b
                a := b
                b := next
                i := i + 1
            }
            return arr
        }

        comptime func buildFixedSquares() -> FixedArray<Int, 4> {
            var out: FixedArray<Int, 4> := [0, 0, 0, 0]
            for i in 0..3 {
                out[i] := (i + 1) * (i + 1)
            }
            return out
        }

        comptime {
            var xs := [10, 20, 30]
            let rem := xs.remove(at: 1)
            if rem != 20 || xs != [10, 30] {
                compileError("comptime array remove/eq failed")
            }
            let fields := reflect.fields(User)
            if fields[2].name() != "active" || fields[2].typeName() != "Bool" {
                compileError("comptime reflect fields indexing failed")
            }
        }

        func main() {
            let userFields := comptime getFieldNames<User>()
            println(userFields)
            let fibs := comptime buildFibonacci(6)
            println(fibs)
            let squares := comptime buildFixedSquares()
            println(squares)
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "[id, name, active]\n[0, 1, 1, 2, 3, 5]\n[1, 4, 9, 16]\n"
        )
    }

    func testComptimeArrayErrors() async throws {
        await assertCompileError("""
        open std.collections
        func main() {
            let x := comptime [1, 2][5]
        }
        """) { err in
            guard case .comptimeError = err else {
                XCTFail("expected comptimeError on out-of-bounds comptime array access, got \(err)")
                return
            }
        }

        await assertCompileError("""
        open std.collections
        struct S { a: Int }
        func main() {
            let fs := comptime reflect.fields(S)
        }
        """) { err in
            guard case .comptimeOnlyTypeUsedAtRuntime = err else {
                XCTFail("expected comptimeOnlyTypeUsedAtRuntime, got \(err)")
                return
            }
        }
    }

    func testGenericArrayFunctionsImplicitReflectionAndNestedComptimeMutation() async throws {
        let genericSource = """
        open std.collections

        func countNonZero<T>(arr: Array<T>, zero: T) -> Int {
            var n := 0
            for item in arr {
                if item != zero {
                    n := n + 1
                }
            }
            return n
        }

        func replaceFirst<T>(arr: Array<T>, val: T) -> Array<T> {
            var copy := arr
            copy[0] := val
            return copy
        }

        object Bag {
            public var items: Array<Int>
            public func init(items: Array<Int>) {
                self.items := items
            }
        }

        comptime func buildBagItems() -> Array<Int> {
            var bag := Bag([1, 2])
            bag.items.add(3)
            bag.items[0] := 10
            return bag.items
        }

        func main() {
            println(countNonZero([0, 1, 0, 2, 3], 0))
            println(replaceFirst(["a", "b"], "z"))
            println(comptime buildBagItems())
        }
        """
        try await assertEqualAsync(try await run(genericSource), "3\n[z, b]\n[10, 2, 3]\n")

        // Reflection lists work via Array<...> indexing & iteration even without `import Collections`.
        let implicitReflectSource = """
        struct Info { a: Int, b: String }
        union Opt = | None | Some(v: Int)

        @sideEffects(IO.Console)
        func log(msg: String) { println(msg) }

        comptime {
            var fieldNames := ""
            for f in reflect.fields(Info) {
                fieldNames := fieldNames ++ f.name()
            }
            if fieldNames != "ab" || reflect.fields(Info)[1].typeName() != "String" {
                compileError("implicit reflect.fields failed")
            }
            if reflect.variants(Opt)[1].name() != "Some" {
                compileError("implicit reflect.variants failed")
            }
            if reflect.params(log)[0].name() != "msg" {
                compileError("implicit reflect.params failed")
            }
            if reflect.annotations(log)[0] != "sideEffects" || !reflect.hasSideEffect(log, "IO.Console") {
                compileError("implicit reflect annotations/effects failed")
            }
        }

        func main() {
            println("ok")
        }
        """
        try await assertEqualAsync(try await run(implicitReflectSource), "ok\n")
    }
}
