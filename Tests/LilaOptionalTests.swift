import XCTest
@testable import LilaCompiler

final class LilaOptionalTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: ((LilaCompileError) -> Void)? = nil
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check?(compileError)
        }
    }

    // MARK: - 1. Built-in Optional<T>, Some, and None without declaration

    func testBuiltinOptionalSomeAndNoneWithoutDeclaration() async throws {
        let source = """
        alias MaybeInt = Optional<Int>

        @sideEffects(IO.Console, Blocking)
        fn show(opt: Optional<Int>) {
            match opt {
                Some(v) => { println(v) }
                None => { println("none") }
            }
        }

        comptime {
            if not reflect.isUnion(Optional<Int>) or reflect.kind(Optional<Int>) != "union" {
                compileError("expected Optional<Int> to be a union")
            }
            let variants := reflect.variants(Optional<Int>)
            if variants.count() != 2 {
                compileError("expected 2 variants on Optional")
            }
            if variants[0].name() != "Some" or variants[1].name() != "None" {
                compileError("unexpected variant names on Optional")
            }
            if variants[0].fieldCount() != 1 or variants[0].fieldName(0) != "value" or variants[0].fieldType(0) != "Int64" {
                compileError("unexpected Some variant field metadata")
            }
            if variants[1].fieldCount() != 0 {
                compileError("expected None to have 0 fields")
            }
        }

        fn main() {
            let o1 := Some(42)
            let o2: Optional<Int> := None
            let o3: Optional<Int32> := Some(7)
            let o4 := Some(value: 15)
            let o5 := Optional<Int>.Some(9)
            let o6 := Optional<Int>.None
            let o7: Optional<Int> := Optional.Some(11)
            let o8: Optional<Int> := Optional.None
            let o9 := MaybeInt.Some(99)
            let o10 := MaybeInt.None

            show(o1)
            show(o2)
            match o3 {
                Optional.Some(v) => { println(v) }
                Optional.None => { println("none32") }
            }
            show(o4)
            show(o5)
            show(o6)
            show(o7)
            show(o8)
            show(o9)
            show(o10)

            println(o1)
            println(o2)
            println(o1 == Optional<Int>.Some(42))
            println(o1 == o2)
            println(o1 != o2)
            println(o2 == o6)
        }
        """
        let expected = """
        42
        none
        7
        15
        9
        none
        11
        none
        99
        none
        Some(value: 42)
        None
        true
        false
        true
        true

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    // MARK: - 2. Cannot redefine built-in Optional

    func testCannotRedefineBuiltinOptional() async throws {
        await assertCompileError("""
        union Optional = | A | B
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Optional"))
        }

        await assertCompileError("""
        struct Optional { x: Int }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Optional"))
        }

        await assertCompileError("""
        object Optional { public let x: Int := 0 }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Optional"))
        }

        await assertCompileError("""
        let Optional := 10
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Optional"))
        }

        await assertCompileError("""
        alias Optional = Int
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Optional"))
        }
    }

    // MARK: - 3. Compile-Time Errors

    func testOptionalCompileErrors() async throws {
        // Bare None without expected type cannot infer T
        await assertCompileError("""
        fn main() {
            let x := None
        }
        """) { err in
            XCTAssertEqual(err, .cannotInferTypeArgument(param: "T", target: "Optional"))
        }

        // Optional<Void> is disallowed
        await assertCompileError("""
        fn main() {
            let x: Optional<Void> := None
        }
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "non-Void type", actual: "Void"))
        }

        // Generic argument count mismatches
        await assertCompileError("""
        fn main() {
            let x: Optional := None
        }
        """) { err in
            XCTAssertEqual(err, .genericArgumentCountMismatch(name: "Optional", expected: 1, actual: 0))
        }

        await assertCompileError("""
        fn main() {
            let x: Optional<Int, String> := None
        }
        """) { err in
            XCTAssertEqual(err, .genericArgumentCountMismatch(name: "Optional", expected: 1, actual: 2))
        }

        // Calling Optional(...) directly is undefinedFunction
        await assertCompileError("""
        fn main() {
            let x := Optional(42)
        }
        """) { err in
            XCTAssertEqual(err, .undefinedFunction("Optional"))
        }

        // Variant argument count mismatches
        await assertCompileError("""
        fn main() {
            let x: Optional<Int> := Some()
        }
        """) { err in
            XCTAssertEqual(err, .argumentCountMismatch(expected: 1, actual: 0))
        }

        await assertCompileError("""
        fn main() {
            let x: Optional<Int> := Some(1, 2)
        }
        """) { err in
            XCTAssertEqual(err, .argumentCountMismatch(expected: 1, actual: 2))
        }

        await assertCompileError("""
        fn main() {
            let x: Optional<Int> := None(1)
        }
        """) { err in
            XCTAssertEqual(err, .argumentCountMismatch(expected: 0, actual: 1))
        }

        // Non-exhaustive match (missing None)
        await assertCompileError("""
        fn main() {
            let x := Some(1)
            match x {
                Some(v) => { println(v) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .nonExhaustiveMatch(union: "Optional<Int64>", missing: ["None"]))
        }

        // Non-exhaustive match (missing Some)
        await assertCompileError("""
        fn main() {
            let x: Optional<Int> := None
            match x {
                None => { println("none") }
            }
        }
        """) { err in
            XCTAssertEqual(err, .nonExhaustiveMatch(union: "Optional<Int64>", missing: ["Some"]))
        }

        // Unreachable / duplicate arm
        await assertCompileError("""
        fn main() {
            let x := Some(1)
            match x {
                _ => {}
                None => {}
            }
        }
        """) { err in
            XCTAssertEqual(err, .unreachableMatchArm(pattern: "None"))
        }

        await assertCompileError("""
        fn main() {
            let x := Some(1)
            match x {
                Some(a) => {}
                Some(b) => {}
                None => {}
            }
        }
        """) { err in
            XCTAssertEqual(err, .unreachableMatchArm(pattern: "Some(b)"))
        }

        // Equality rejected when T is a function type
        await assertCompileError("""
        fn id(x: Int) -> Int = x
        fn main() {
            let a: Optional<(Int) -> Int> := Some(id)
            let b: Optional<(Int) -> Int> := None
            let eq := a == b
        }
        """)
    }

    // MARK: - 4. Coexistence with User Unions & Shadowing

    func testCoexistenceWithUserUnionsAndShadowing() async throws {
        let source = """
        union Maybe<T> =
            | Some(v: T)
            | None

        fn main() {
            let o1: Optional<Int> := Some(10)
            let o2: Optional<Int> := None
            let m1: Maybe<Int> := Some(20)
            let m2 := Maybe<Int>.None

            match o1 {
                Some(v) => { println(v) }
                None => { println("o-none") }
            }
            match o2 {
                Some(v) => { println(v) }
                None => { println("o-none") }
            }
            match m1 {
                Some(v) => { println(v) }
                None => { println("m-none") }
            }
            match m2 {
                Some(v) => { println(v) }
                None => { println("m-none") }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "10\no-none\n20\nm-none\n")

        // Unconstrained Some / None when user Maybe<T> is also in scope is ambiguous
        await assertCompileError("""
        union Maybe<T> = | Some(v: T) | None
        fn main() {
            let x := Some(1)
        }
        """) { err in
            guard case .ambiguousVariant(let variant, let unions) = err.kind else {
                XCTFail("expected ambiguousVariant, got \(err)")
                return
            }
            XCTAssertEqual(variant, "Some")
            XCTAssertEqual(unions.sorted(), ["Maybe", "Optional"])
        }

        await assertCompileError("""
        union Maybe<T> = | Some(v: T) | None
        fn main() {
            let x := None
        }
        """) { err in
            guard case .ambiguousVariant(let variant, let unions) = err.kind else {
                XCTFail("expected ambiguousVariant, got \(err)")
                return
            }
            XCTAssertEqual(variant, "None")
            XCTAssertEqual(unions.sorted(), ["Maybe", "Optional"])
        }

        // Local or type shadowing of Some/None while Optional.Some / Optional<T>.None still work
        let shadowed = """
        struct Some { x: Int }

        fn main() {
            let None := 99
            let s := Some(x: 5)
            let o1: Optional<Int> := Optional.Some(s.x + None)
            let o2 := Optional<Int>.None
            match o1 {
                Optional.Some(v) => { println(v) }
                Optional.None => { println("none") }
            }
            match o2 {
                Optional.Some(v) => { println(v) }
                Optional.None => { println("none") }
            }
        }
        """
        try await assertEqualAsync(try await run(shadowed), "104\nnone\n")
    }

    // MARK: - 5. Generics, Nesting, and Result<T, E> Interaction

    func testGenericsNestingAndResultInteraction() async throws {
        let source = """
        fn unwrapOr<T>(opt: Optional<T>, fallback: T) -> T {
            match opt {
                Some(v) => { return v }
                None => { return fallback }
            }
        }

        fn findEven(n: Int) -> Optional<Int> {
            if n == 0 {
                return None
            }
            return Some(n * 2)
        }

        fn toResult(opt: Optional<Int>) -> Result<Int, String> {
            match opt {
                Some(v) => { return Ok(v) }
                None => { return Err("missing") }
            }
        }

        fn doubleViaResult(n: Int) -> Result<Optional<Int>, String> {
            let val := try toResult(findEven(n))
            return Ok(Some(val + 1))
        }

        fn main() {
            println(unwrapOr(findEven(4), -1))
            println(unwrapOr(findEven(0), -1))

            let nested: Optional<Optional<Int>> := Some(Some(77))
            let nestedNone: Optional<Optional<Int>> := Some(None)
            match nested {
                Some(Some(v)) => { println(v) }
                Some(None) => { println("inner-none") }
                None => { println("outer-none") }
            }
            match nestedNone {
                Some(Some(v)) => { println(v) }
                Some(None) => { println("inner-none") }
                None => { println("outer-none") }
            }

            match doubleViaResult(5) {
                Ok(Some(v)) => { println(v) }
                Ok(None) => { println("ok-none") }
                Err(e) => { println(e) }
            }
            match doubleViaResult(0) {
                Ok(Some(v)) => { println(v) }
                Ok(None) => { println("ok-none") }
                Err(e) => { println(e) }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "8\n-1\n77\ninner-none\n11\nmissing\n")
    }

    // MARK: - 6. Comptime Evaluation & Purity

    func testComptimeAndPurityWithOptional() async throws {
        let source = """
        @sideEffects(Pure) fn safeDiv(a: Int, b: Int) -> Optional<Int> {
            if b == 0 {
                return None
            }
            return Some(a div b)
        }

        comptime fn ctLookup(flag: Bool) -> Optional<Int> {
            if flag {
                return Some(123)
            }
            return None
        }

        comptime {
            match ctLookup(true) {
                Some(v) => {
                    if v != 123 { compileError("expected 123") }
                }
                None => { compileError("expected Some") }
            }
            match ctLookup(false) {
                Some(_) => { compileError("expected None") }
                None => {}
            }
        }

        fn main() {
            let folded := comptime ctLookup(true)
            match folded {
                Some(v) => { println(v) }
                None => { println("none") }
            }
            match safeDiv(20, 4) {
                Some(v) => { println(v) }
                None => { println("div0") }
            }
            match safeDiv(20, 0) {
                Some(v) => { println(v) }
                None => { println("div0") }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "123\n5\ndiv0\n")
    }

    // MARK: - 7. Pointers, deinit, Isolation, and Concurrency

    func testPointersDeinitIsolationAndConcurrency() async throws {
        let deinitSource = """
        struct Resource {
            id: Int
            deinit {
                println("freed")
            }
        }

        fn makeResource(create: Bool) -> Optional<single const ptr Resource> {
            if not create {
                return None
            }
            return Some(Resource(id: 10))
        }

        fn main() {
            match makeResource(true) {
                Some(p) => { println(p.id) }
                None => { println("none") }
            }
            match makeResource(false) {
                Some(p) => { println(p.id) }
                None => { println("none") }
            }
            if true {
                let held := makeResource(true)
                let empty1: Optional<single const ptr Resource> := None
                let empty2: Optional<single const ptr Resource> := Optional.None
            }
            println("after")
        }
        """
        try await assertEqualAsync(try await run(deinitSource), "10\nfreed\nnone\nfreed\nafter\n")

        // Read-only borrow match on addressable non-copyable Optional<single const ptr Resource> succeeds without freeing early
        let borrowMatchSource = """
        struct Resource {
            id: Int
            deinit {
                println("freed")
            }
        }
        fn makeResource() -> Optional<single const ptr Resource> = Some(Resource(id: 1))
        fn main() {
            let a := makeResource()
            match a {
                Some(p) => { println(p.id) }
                None => { println("none") }
            }
            println("after")
        }
        """
        try await assertEqualAsync(try await run(borrowMatchSource), "1\nafter\nfreed\n")

        // Cannot escape borrowed payload from match on addressable non-copyable Optional<single const ptr Resource>
        await assertCompileError("""
        struct Resource { id: Int }
        fn makeResource() -> Optional<single const ptr Resource> = Some(Resource(id: 1))
        fn leak() -> Optional<single const ptr Resource> {
            let a := makeResource()
            match a {
                Some(p) => { return Some(take p) }
                None => { return None }
            }
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                XCTFail("expected pointerError, got \(err)")
                return
            }
        }

        // Isolated field can hold Optional<multiple const ptr Node> (Frozen allowed in V2 §4.3)
        let isoOptMultipleOk = """
        struct Node { v: Int }
        object Holder {
            isolated var opt: Optional<multiple const ptr Node>
            public fn read() -> Int {
                match self.opt {
                    Some(n) => { return n.v }
                    None => { return 0 }
                }
            }
        }
        fn main() {
            let n: multiple const ptr Node := Node(v: 12)
            let h := Holder(opt: Some(n))
            println(h.read())
        }
        """
        try await assertEqualAsync(try await run(isoOptMultipleOk), "12\n")

        // Read-only borrow match on isolated Optional<single mut ptr Data> succeeds for copying out Int; escaping fails
        let isoOptMatchOk = """
        struct Data { v: Int }
        object Holder {
            isolated var opt: Optional<single mut ptr Data>
            public fn read() -> Int {
                match self.opt {
                    None => { return 0 }
                    Some(p) => { return p.v }
                }
            }
        }
        fn main() {
            let h := Holder(opt: Some(Data(v: 33)))
            println(h.read())
        }
        """
        try await assertEqualAsync(try await run(isoOptMatchOk), "33\n")

        await assertCompileError("""
        struct Data { v: Int }
        object Holder {
            isolated var opt: Optional<single mut ptr Data>
            public fn leak() -> single mut ptr Data {
                match self.opt {
                    None => { return Data(v: 0) }
                    Some(p) => { return take p }
                }
            }
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                XCTFail("expected pointerError, got \(err)")
                return
            }
        }

        // Returning Optional<Int> from std.threads.launch / std.threads.join
        let threadSource = """
        @sideEffects(Pure) fn computeOpt(ok: Bool) -> Optional<Int> {
            if ok {
                return Some(88)
            }
            return None
        }

        fn main() {
            let h1 := std.threads.launch(invocation computeOpt(true))
            let h2 := std.threads.launch(invocation computeOpt(false))
            match std.threads.join(take h1) {
                Some(v) => { println(v) }
                None => { println("none") }
            }
            match std.threads.join(take h2) {
                Some(v) => { println(v) }
                None => { println("none") }
            }
        }
        """
        try await assertEqualAsync(try await run(threadSource), "88\nnone\n")
    }

    // MARK: - 8. Modules, Visibility, and REPL

    func testModulesVisibilityAndREPL() async throws {
        let mod = LilaSourceFile(name: "lookup.lila", source: """
        module Lookup

        public union Alt<T> = | Some(v: T) | None

        public fn findPositive(x: Int) -> Optional<Int> {
            if x > 0 {
                return Some(x)
            }
            return None
        }

        public fn findAlt(x: Int) -> Alt<Int> {
            if x > 0 {
                return Some(x * 10)
            }
            return None
        }
        """)
        let main = LilaSourceFile(name: "main.lila", source: """
        open Lookup

        fn main() {
            match findPositive(5) {
                Some(v) => { println(v) }
                None => { println("none") }
            }
            match findPositive(-1) {
                Some(v) => { println(v) }
                None => { println("none") }
            }
            match findAlt(3) {
                Some(v) => { println(v) }
                None => { println("alt-none") }
            }
        }
        """)
        let output = try await LilaRunner.runAndCaptureOutput(files: [mod, main])
        await assertEqualAsync(output, "5\nnone\n30\n")

        // Unconstrained Some/None with opened Alt<T> in scope is ambiguous
        let ambMain = LilaSourceFile(name: "main.lila", source: """
        open Lookup

        fn main() {
            let x := Some(1)
        }
        """)
        await assertThrowsAsync(
            try await LilaRunner.runAndCaptureOutput(files: [mod, ambMain])
        ) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .ambiguousVariant(let variant, let unions) = typedErr.kind else {
                XCTFail("expected ambiguousVariant, got \(err)")
                return
            }
            XCTAssertEqual(variant, "Some")
            XCTAssertEqual(unions.count, 2)
            XCTAssertTrue(unions.contains("Optional"))
        }

        // Cannot declare a module named Optional
        let modOptional = LilaSourceFile(name: "opt.lila", source: """
        module Optional
        public fn f() -> Int = 1
        """)
        let okMain = LilaSourceFile(name: "main.lila", source: "fn main() {}")
        await assertThrowsAsync(
            try await LilaRunner.runAndCaptureOutput(files: [modOptional, okMain])
        ) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInType("Optional"))
        }

        // Public function exposing a private type via Optional<Secret>
        let leakMod = LilaSourceFile(name: "leak.lila", source: """
        module Leak

        struct Secret { code: Int }

        public fn expose() -> Optional<Secret> {
            return None
        }
        """)
        let leakMain = LilaSourceFile(name: "main.lila", source: "fn main() {}")
        await assertThrowsAsync(
            try await LilaRunner.runAndCaptureOutput(files: [leakMod, leakMain])
        ) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .publicSignatureExposesLessVisibleType = typedErr.kind else {
                XCTFail("expected publicSignatureExposesLessVisibleType, got \(err)")
                return
            }
        }

        // Interactive REPL
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            fn nonZero(x: Int) -> Optional<Int> {
                if x == 0 { return None }
                return Some(x)
            }
            """,
            session: env
        )
        let replOut = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            let a := Some(10)
            let b: Optional<Int> := None
            match nonZero(5) {
                Some(v) => { println(v) }
                None => { println("none") }
            }
            match nonZero(0) {
                Some(v) => { println(v) }
                None => { println("none") }
            }
            println(a)
            println(b)
            """,
            session: env
        )
        await assertEqualAsync(replOut.output, "5\nnone\nSome(value: 10)\nNone\n")
    }
}
