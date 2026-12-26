import XCTest
@testable import LilaCompiler

final class LilaWhereModuleTests: LilaTestCase {
    private func runOutput(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func runWithWarnings(_ source: String) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureOutputWithWarnings(source: source)
    }

    private func checkWithWarnings(_ source: String) throws -> [LilaCompileWarning] {
        try LilaRunner.checkOnlyWithWarnings(files: [LilaSourceFile(name: "main.lila", source: source)])
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(try await runOutput(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    // MARK: - 1. Syntax & Parsing

    func testSyntaxFormsAndFormatting() async throws {
        let source = """
        // Empty where block, multiline placement, same-line and next-line braceless forms, expression bodies
        fn emptyWhere(x: Int) -> Int {
            return x + 1
        } where {}

        fn bracelessSameLine(x: Int) -> Int = double(x) where fn double(a) = a * 2

        fn bracelessNextLine(a: Int, b: Int) -> Int {
            return square(a) + square(b)
        }
        where
            fn square(n) = n * n

        fn bracedMultiline(n: Int) -> Int {
            return inc(triple(n))
        }
        where {
            fn triple(v) = v * 3
            fn inc(v) = v + 1
        }

        fn withAnnotatedBraceless(x: Int) -> Int = helper(x)
        where
            @sideEffects(Pure) fn helper(v) = v + 10

        fn main() {
            println(emptyWhere(4))
            println(bracelessSameLine(5))
            println(bracelessNextLine(3, 4))
            println(bracedMultiline(4))
            println(withAnnotatedBraceless(2))
        }
        """
        try await assertEqualAsync(try await runOutput(source), "5\n10\n25\n13\n12\n")
    }

    func testWhereParseErrors() {
        let invalidSources: [(source: String, message: String, line: Int, column: Int)] = [
            // Second where clause on same callable
            ("""
            fn f() -> Int = 1
            where { fn a() = 1 }
            where { fn b() = 2 }
            """, "a declaration may have at most one 'where' clause", 3, 1),
            // Opening '{' on subsequent line
            ("""
            fn f() -> Int = a()
            where
            {
                fn a() = 1
            }
            """, "opening '{' of 'where' block must appear on the same line as 'where'", 3, 1),
            // Stray where without preceding callable
            ("""
            let x := 1
            where { fn a() = 1 }
            """, "'where' must immediately follow a callable or object declaration", 2, 1),
            // `where` reserved keyword cannot be used as identifier
            ("fn where() -> Int = 1", "'where' is a reserved keyword and cannot be used as function name", 1, 4),
            ("let where := 5", "'where' is a reserved keyword and cannot be used as variable name", 1, 5),
        ]
        for item in invalidSources {
            assertParseError(
                item.source,
                messageContaining: item.message,
                expectedLine: item.line,
                expectedColumn: item.column,
                file: #filePath,
                line: #line
            )
        }
    }

    // MARK: - 2. Permitted & Forbidden Declarations + `open` Scoping

    func testPermittedDeclarationsAndConstantOrdering() async throws {
        let source = """
        open std.collections

        fn runDemo() -> Int {
            let pair := Boxed(first: OFFSET, second: comptime scaled(BASE))
            let shape := Shape.Rect(w: pair.first, h: pair.second)
            let tagged := MyTag(pair.second)
            var obj := Accum(start: Int(tagged))
            obj.add(step())
            return matchArea(shape) + obj.read()
        }
        where {
            // Constants intentionally out of dependency order (sorted topologically & evaluated at compile time)
            let OFFSET := BASE + 2
            let BASE := 3

            struct Boxed {
                first: Int
                second: Int
            }

            union Shape =
                | Rect(w: Int, h: Int)
                | Empty

            newtype MyTag = Int

            alias StepFn = step
            alias TagAlias = MyTag

            typespec Combiner = object {
                fn combine(a: Int, b: Int) -> Int
            }

            sealed typespec LocalFlag for Int, String = object {}

            comptime {
                let check := scaled(4)
                if check != 12 {
                    compileError("unexpected comptime value in where")
                }
            }

            object Accum {
                private var total: Int
                public fn init(start: Int) { self.total := start }
                public mutating fn add(delta: Int) { self.total := self.total + delta }
                public fn read() -> Int = self.total
            }

            comptime fn scaled(x: Int) -> Int = x * BASE
            fn step() -> Int = StepFnImpl()
            fn StepFnImpl() -> Int = 5

            fn matchArea(s: Shape) -> Int {
                match s {
                    Rect(w, h) => { return w * h }
                    Empty => { return 0 }
                }
            }
        }

        fn main() {
            println(runDemo())
        }
        """
        // OFFSET = 5, BASE = 3, scaled(3) = 9 => Rect(5, 9) => 45; Accum(9 + 5 = 14) => 45 + 14 = 59
        try await assertEqualAsync(try await runOutput(source), "59\n")
    }

    func testCircularWhereConstantsRejected() async {
        let source = """
        fn test() -> Int = A
        where {
            let A := B + 1
            let B := A + 1
        }
        fn main() { println(test()) }
        """
        await assertCompileError(source) { err in
            guard case .circularConstant(let cycle) = err.kind else {
                return XCTFail("Expected circularConstant, got \(err)")
            }
            XCTAssertTrue(cycle.contains("test.where.A"), "cycle: \(cycle)")
            XCTAssertTrue(cycle.contains("test.where.B"), "cycle: \(cycle)")
        }
    }

    func testForbiddenConstructsInsideWhere() async {
        let cases: [(source: String, expectedKind: String)] = [
            // var not allowed
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { var count := 0 }
            """, "mutable 'var' declaration"),
            // visibility modifiers directly inside where not allowed
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { public fn g() = 1 }
            """, "visibility modifier 'public'"),
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { private let c := 1 }
            """, "visibility modifier 'private'"),
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { isolated struct S { x: Int } }
            """, "visibility modifier 'isolated'"),
            // module declaration inside where not allowed
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { module M { public fn g() -> Int = 1 } }
            """, "'module' declaration"),
            // executable statement directly inside where not allowed
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { println("hi") }
            """, "executable statement"),
            ("""
            fn main() { println(f()) }
            fn f() -> Int = 1 where { if true { return 1 } }
            """, "executable statement"),
        ]
        for item in cases {
            await assertCompileError(item.source) { err in
                guard case .whereDeclNotAllowed(let kind) = err.kind else {
                    return XCTFail("Expected whereDeclNotAllowed, got \(err)")
                }
                XCTAssertEqual(kind, item.expectedKind)
            }
        }
    }

    func testOpenInsideWhereDoesNotLeak() async throws {
        let okSource = """
        module HelperMod {
            public fn magic() -> Int = 77
        }

        fn run() -> Int = getMagic()
        where {
            open HelperMod
            fn getMagic() = magic()
        }

        fn main() {
            println(run())
        }
        """
        try await assertEqualAsync(try await runOutput(okSource), "77\n")

        let leakSource = """
        module HelperMod {
            public fn magic() -> Int = 77
        }

        fn run() -> Int {
            // `magic` was only opened inside `where`, so it must NOT be visible in `run`'s body
            return magic()
        }
        where {
            open HelperMod
            let dummy := 1
        }

        fn main() {
            println(run())
        }
        """
        await assertCompileError(leakSource) { err in
            guard case .undefinedFunction(let name) = err.kind else {
                return XCTFail("Expected undefinedFunction, got \(err)")
            }
            XCTAssertEqual(name, "magic")
            XCTAssertNotNil(err.span)
            XCTAssertEqual(err.span?.line, 7)
            XCTAssertEqual(err.span?.column, 12)
        }
    }

    // MARK: - 3. Type Inference Rules

    func testTypeInferenceSuccessCases() async throws {
        let source = """
        struct Box {
            val: Int32
        }

        fn demo(v: Int32, flag: Bool) -> Int {
            let b := makeBox(v)
            let scaled := scaleFloat(2.5)
            doLog(v)
            let fib := fact(5)
            let mutual := isEven(6)
            let boxedPtr: single const ptr Box := Box(val: Int32(9))
            let moved := consumeBox(take boxedPtr)
            return Int(b.val) + Int(scaled) + fib + (mutual ? 1 : 0) + Int(moved) + pick(flag, 10, 20) + useTwice(4)
        }
        where {
            // Single & mixed params, body constraint from struct field + literal specialization to Int32
            fn makeBox(x) = Box(val: x)

            // Float literal defaulting to Float64
            fn scaleFloat(f) = f * 2.0

            // Block body with no `return expr` -> infers Void
            fn doLog(x: Int32) {
                if x < Int32(0) {
                    return
                }
            }

            // Explicit `take` inferred from call site
            fn consumeBox(take b) = b.val

            // Self-recursion with base case + int literal defaulting to Int
            fn fact(n) {
                if n <= 1 { return 1 }
                return n * fact(n - 1)
            }

            // Mutual recursion
            fn isEven(n) -> Bool {
                if n == 0 { return true }
                return isOdd(n - 1)
            }
            fn isOdd(n) {
                if n == 0 { return false }
                return isEven(n - 1)
            }

            // Binary operator and conditional expression inference
            fn pick(cond: Bool, a, b) {
                if cond { return a }
                return b
            }

            // Chained inference across helpers
            fn inc(x) = x + 1
            fn useTwice(x) = inc(inc(x))
        }

        fn higherOrder(f: (Int) -> Int, x: Int) -> Int = f(x)

        fn passAsValue() -> Int = higherOrder(triple, 7)
        where
            fn triple(x) = x * 3

        fn main() {
            println(demo(Int32(3), true))
            println(passAsValue())
        }
        """
        // Wait: LILA doesn't have ternary `?:`; let's use simple helper or remove `?:` below!
        let validSource = source.replacingOccurrences(of: "(mutual ? 1 : 0)", with: "boolToInt(mutual)")
            .replacingOccurrences(
                of: "return Int(b.val) + Int(scaled) + fib + boolToInt(mutual) + Int(moved) + pick(flag, 10, 20) + useTwice(4)",
                with: "return Int(b.val) + Int(scaled) + fib + boolToInt(mutual) + Int(moved) + pick(flag, 10, 20) + useTwice(4)"
            )
            .replacingOccurrences(
                of: "fn useTwice(x) = inc(inc(x))",
                with: """
                fn useTwice(x) = inc(inc(x))
                fn boolToInt(b) { if b { return 1 }; return 0 }
                """
            )
        // 3 + 5 + 120 + 1 + 9 + 10 + 6 = 154
        try await assertEqualAsync(try await runOutput(validSource), "154\n21\n")
    }

    func testTypeInferenceFailureCases() async {
        // 1. Uncalled unannotated helper -> cannotInferWhereParamType
        await assertCompileError("""
        fn f() -> Int = 1
        where { fn unused(x) = x }
        fn main() { println(f()) }
        """) { err in
            guard case .cannotInferWhereParamType(let funcName, let paramName) = err.kind else {
                return XCTFail("Expected cannotInferWhereParamType, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("unused"), "funcName: \(funcName)")
            XCTAssertEqual(paramName, "x")
            XCTAssertNotNil(err.span)
        }

        // 2. Conflicting call sites (Int vs String)
        await assertCompileError("""
        fn f() -> Int {
            let _ := id("hi")
            return id(1)
        }
        where { fn id(x) = x }
        fn main() { println(f()) }
        """) { err in
            guard case .conflictingInferredType(let funcName, let subject, let first, let second) = err.kind else {
                return XCTFail("Expected conflictingInferredType, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("id"), "funcName: \(funcName)")
            XCTAssertTrue(subject.contains("parameter 'x'"), "subject: \(subject)")
            XCTAssertEqual(first, "String")
            XCTAssertEqual(second, "Int literal")
            XCTAssertNotNil(err.span)
        }

        // 3. Conflicting integer widths (Int32 vs Int64)
        await assertCompileError("""
        fn f() -> Int {
            let _ := id(Int32(1))
            return id(2)
        }
        where { fn id(x) = x }
        fn main() { println(f()) }
        """) { err in
            guard case .conflictingInferredType(let funcName, let subject, let first, let second) = err.kind else {
                return XCTFail("Expected conflictingInferredType, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("id"), "funcName: \(funcName)")
            XCTAssertTrue(subject.contains("parameter 'x'"), "subject: \(subject)")
            XCTAssertEqual(first, "Int32")
            XCTAssertEqual(second, "Int64")
            XCTAssertNotNil(err.span)
        }

        // 4. Ungrounded recursion cycle (caller does NOT constrain return type)
        await assertCompileError("""
        fn test() {
            let _ := a(1)
        }
        where {
            fn a(x) = b(x)
            fn b(x) = a(x)
        }
        fn main() { test() }
        """) { err in
            guard case .cannotInferWhereReturnType(let funcName) = err.kind else {
                return XCTFail("Expected cannotInferWhereReturnType, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("a"), "funcName: \(funcName)")
            XCTAssertNotNil(err.span)
        }

        // 5. Mixed bare `return` and `return expr`
        await assertCompileError("""
        fn f(b: Bool) -> Int {
            let _ := helper(b)
            return 0
        }
        where {
            fn helper(b) {
                if b { return }
                return 42
            }
        }
        fn main() { println(f(true)) }
        """) { err in
            guard case .conflictingInferredType(let funcName, let subject, let first, let second) = err.kind else {
                return XCTFail("Expected conflictingInferredType, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("helper"), "funcName: \(funcName)")
            XCTAssertTrue(subject.contains("return type"), "subject: \(subject)")
            XCTAssertEqual(first, "Void")
            XCTAssertEqual(second, "non-Void")
            XCTAssertNotNil(err.span)
        }

        // 6. Generic where function cannot omit param or return types
        let genericOmitted = """
        fn f() -> Int = id<Int>(1)
        where { fn id<T>(x) = x }
        fn main() { println(f()) }
        """
        assertParseError(genericOmitted, messageContaining: "expected ':'", expectedLine: 2, expectedColumn: 19, file: #filePath, line: #line)
    }

    // MARK: - 4. Privacy, Signature Isolation, Capture Rules, Collisions & Shadowing

    func testPrivacyAndSignatureIsolation() async {
        // External function cannot call a `where` helper
        await assertCompileError("""
        fn foo() -> Int = bar()
        where fn bar() = 10

        fn main() {
            println(bar())
        }
        """) { err in
            guard case .undefinedFunction(let name) = err.kind else {
                return XCTFail("Expected undefinedFunction, got \(err)")
            }
            XCTAssertTrue(name.hasSuffix("bar"), "name: \(name)")
            XCTAssertNotNil(err.span)
            XCTAssertEqual(err.span?.line, 5)
        }

        // Enclosing signature cannot reference private `where` type
        await assertCompileError("""
        fn make() -> Secret = Secret(x: 1)
        where struct Secret { x: Int }

        fn main() {
            let _ := make()
        }
        """) { err in
            guard case .undefinedType(let name) = err.kind else {
                return XCTFail("Expected undefinedType, got \(err)")
            }
            XCTAssertEqual(name, "Secret")
            XCTAssertNotNil(err.span)
        }
    }

    func testNoCaptureOfEnclosingParametersOrLocals() async {
        // Capturing enclosing parameter
        await assertCompileError("""
        fn f(param: Int) -> Int = helper()
        where fn helper() = param + 1
        fn main() { println(f(5)) }
        """) { err in
            guard case .undefinedVariable(let name) = err.kind else {
                return XCTFail("Expected undefinedVariable, got \(err)")
            }
            XCTAssertEqual(name, "param")
            XCTAssertNotNil(err.span)
        }

        // Capturing outer local variable
        await assertCompileError("""
        fn main() {
            let local := 10
            fn inner() -> Int = helper()
            where fn helper() = local + 1
            println(inner())
        }
        """) { err in
            guard case .cannotCaptureLocalVariable(let name, let whereContext) = err.kind else {
                return XCTFail("Expected cannotCaptureLocalVariable, got \(err)")
            }
            XCTAssertEqual(name, "local")
            XCTAssertTrue(whereContext.hasSuffix("inner"), "whereContext: \(whereContext)")
            XCTAssertNotNil(err.span)
        }
    }

    func testNameCollisionErrors() async {
        // Built-in type redefinition
        await assertCompileError("""
        fn f() -> Int = 1 where { struct Int { x: Int } }
        fn main() { println(f()) }
        """) { err in
            guard case .cannotRedefineBuiltInType(let name) = err.kind else {
                return XCTFail("Expected cannotRedefineBuiltInType, got \(err)")
            }
            XCTAssertEqual(name, "Int")
        }

        // Duplicate name inside same where
        await assertCompileError("""
        fn f() -> Int = 1 where {
            fn h() = 1
            fn h() = 2
        }
        fn main() { println(f()) }
        """) { err in
            guard case .duplicateDeclaration(let name) = err.kind else {
                return XCTFail("Expected duplicateDeclaration, got \(err)")
            }
            XCTAssertTrue(name.hasSuffix("h"), "name: \(name)")
        }

        // Collision with enclosing function name
        await assertCompileError("""
        fn f() -> Int = 1 where { fn f() = 2 }
        fn main() { println(f()) }
        """) { err in
            guard case .whereDeclConflictsWithEnclosing(let name, let enclosing) = err.kind else {
                return XCTFail("Expected whereDeclConflictsWithEnclosing, got \(err)")
            }
            XCTAssertEqual(name, "f")
            XCTAssertTrue(enclosing.hasSuffix("f"), "enclosing: \(enclosing)")
        }

        // Collision with enclosing parameter name
        await assertCompileError("""
        fn f(x: Int) -> Int = x where { fn x() = 2 }
        fn main() { println(f(1)) }
        """) { err in
            guard case .whereDeclConflictsWithParameter(let name, let param, let enclosing) = err.kind else {
                return XCTFail("Expected whereDeclConflictsWithParameter, got \(err)")
            }
            XCTAssertEqual(name, "x")
            XCTAssertEqual(param, "x")
            XCTAssertTrue(enclosing.hasSuffix("f"), "enclosing: \(enclosing)")
        }

        // Collision with visible module name
        await assertCompileError("""
        module MyMod { public fn v() -> Int = 1 }
        fn f() -> Int = 1 where { fn MyMod() = 2 }
        fn main() { println(f()) }
        """) { err in
            guard case .nameShadowsModule(let name, let module) = err.kind else {
                return XCTFail("Expected nameShadowsModule, got \(err)")
            }
            XCTAssertEqual(name, "MyMod")
            XCTAssertEqual(module, "MyMod")
        }
    }

    func testShadowingEmitsWarningAndResolvesToWhereDeclaration() async throws {
        // Shadowing outer module-level declaration
        let outerModuleShadow = """
        fn val() -> Int = 100

        fn useShadow() -> Int = val()
        where
            fn val() = 42

        fn main() {
            println(useShadow())
            println(val())
        }
        """
        let (out1, warn1) = try await runWithWarnings(outerModuleShadow)
        XCTAssertEqual(out1, "42\n100\n")
        XCTAssertEqual(warn1.count, 1)
        XCTAssertTrue(warn1[0].description.contains("shadows"), "Expected shadowing warning, got \(warn1[0])")

        // Shadowing outer `open`ed module declaration AND outer local binding
        let openAndLocalShadow = """
        module M { public fn target() -> Int = 10 }
        open M

        fn main() {
            let localVal := 9
            fn inner() -> Int = target() + localVal()
            where {
                fn target() = 20
                fn localVal() = 5
            }
            println(inner())
            println(target())
            println(localVal)
        }
        """
        let (out2, warn2) = try await runWithWarnings(openAndLocalShadow)
        XCTAssertEqual(out2, "25\n10\n9\n")
        XCTAssertEqual(warn2.count, 2)
    }

    // MARK: - 5. First-Class Escaping & Threads

    func testFirstClassEscapingAndConcurrency() async throws {
        let source = """
        fn makeAdder() -> @sideEffects(Pure) (Int) -> Int {
            return addTen
        }
        where
            @sideEffects(Pure) fn addTen(x) = x + 10

        @sideEffects(Pure) fn worker(n: Int) -> Int = double(n)
        where
            @sideEffects(Pure) fn double(v) = v * 2

        fn main() {
            let adder := makeAdder()
            println(adder(5))

            let handle := std.threads.launch(invocation worker(21))
            println(std.threads.join(take handle))
        }
        """
        try await assertEqualAsync(try await runOutput(source), "15\n42\n")
    }

    // MARK: - 6. Generics, Objects & Nested `where`

    func testGenericsAndComptimeParametersInWhere() async throws {
        let source = """
        fn scaleTwice<T: Number>(x: T, f: T) -> T {
            return step(step(x, f), f)
        }
        where
            fn step(a: T, b: T) -> T = a * b

        fn addConst<comptime N: Int>(x: Int) -> Int {
            return addN(x)
        }
        where
            fn addN(v) = v + N

        object Box<T> {
            private var value: T
            public fn init(v: T) { self.value := v }
            public fn mapDoubled(factor: T) -> T = combine(self.value, factor)
            where
                fn combine(a: T, b: T) -> T = a
        }

        fn main() {
            println(scaleTwice(2, 3))
            println(scaleTwice(1.5, 2.0))
            println(addConst<100>(23))
            let b := Box<String>(v: "ok")
            println(b.mapDoubled("ignored"))
        }
        """
        try await assertEqualAsync(try await runOutput(source), "18\n6.0\n123\nok\n")
    }

    func testObjectCallablesWhereAndPrivacyRules() async throws {
        let validSource = """
        object Counter {
            private var count: Int := 0

            public fn init(initial: Int) {
                self.count := normalize(initial)
            }
            where
                fn normalize(x) {
                    if x < 0 { return 0 }
                    return x
                }

            public mutating fn addTwice(delta: Int) {
                let inc := twice(delta)
                self.count := self.count + inc
            }
            where
                fn twice(x) = x + x

            public fn readBoth(other: Self) -> Int = sumPrivate(other)
            where
                fn sumPrivate(o: Self) -> Int = o.count

            public operator +(a: Self, b: Self) -> Self {
                return Counter(initial: combine(a.count, b.count))
            }
            where
                fn combine(x, y) = x + y
        }

        @sideEffects(IO.Console, Blocking) object Resource {
            private var id: Int
            public fn init(id: Int) { self.id := id }
            @sideEffects(IO.Console, Blocking) deinit {
                logCleanup(self.id)
            }
            where
                @sideEffects(IO.Console, Blocking) fn logCleanup(v: Int) {
                    print("deinit ")
                    println(v)
                }
        }

        @sideEffects(IO.Console, Blocking) fn runScoped() {
            let _ := Resource(id: 99)
        }

        fn main() {
            var c1 := Counter(initial: -5)
            c1.addTwice(3)
            let c2 := Counter(initial: 4)
            let c3 := c1 + c2
            println(c1.readBoth(c3))
            runScoped()
        }
        """
        try await assertEqualAsync(try await runOutput(validSource), "10\ndeinit 99\n")

        // Error: referencing `self` or isolated field inside `where` of object method
        await assertCompileError("""
        object Bad {
            isolated var x: Int := 1
            public fn get() -> Int = readX()
            where fn readX() = self.x
        }
        fn main() { let b := Bad(); println(b.get()) }
        """) { err in
            guard case .closureError(let message) = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
            XCTAssertTrue(message.contains("'self'"), "message: \(message)")
            XCTAssertTrue(message.contains("capture list"), "message: \(message)")
            XCTAssertNotNil(err.span)
        }
    }

    func testNestedWhereScopingAndPrivacy() async throws {
        let validSource = """
        fn outer(x: Int) -> Int {
            return mid(x)
        }
        where {
            fn mid(y) = leaf(y) + 1
            where
                fn leaf(z) = z * 10
        }

        fn main() {
            println(outer(3))
        }
        """
        try await assertEqualAsync(try await runOutput(validSource), "31\n")

        // Nested `where` inference resolves its own constants and local types in its own scope.
        let nestedInferenceSource = """
        fn outerConst(x: Int) -> Int = mid(x)
        where {
            fn mid(y) = leaf(y)
            where {
                let factor := 10
                fn leaf(z) = factor
            }
        }

        fn outerStruct(x: Int) -> Int = mid(x)
        where {
            fn mid(y) = leaf(Box(v: y)).v
            where {
                struct Box { v: Int }
                fn leaf(b) = b
            }
        }

        fn main() {
            println(outerConst(3))
            println(outerStruct(7))
        }
        """
        try await assertEqualAsync(try await runOutput(nestedInferenceSource), "10\n7\n")

        // Inner `where` helper is NOT visible in outer enclosing function's body
        await assertCompileError("""
        fn outer(x: Int) -> Int {
            return leaf(x)
        }
        where {
            fn mid(y) = leaf(y)
            where
                fn leaf(z) = z * 10
        }
        fn main() { println(outer(3)) }
        """) { err in
            guard case .cannotInferWhereParamType(let funcName, let paramName) = err.kind else {
                return XCTFail("Expected cannotInferWhereParamType, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("mid"), "funcName: \(funcName)")
            XCTAssertEqual(paramName, "y")
            XCTAssertNotNil(err.span)
        }
    }

    // MARK: - 7. Side Effects, Purity, Comptime, Reflection & REPL

    func testSideEffectsAndPurityInheritance() async throws {
        let validSource = """
        @sideEffects(IO.Console, Blocking) fn logIt(msg: String) {
            emit(msg)
        }
        where {
            // Unannotated inherits @sideEffects(IO.Console)
            fn emit(s) { println(s) }
            // Restricting to @sideEffects(Pure) is allowed
            @sideEffects(Pure) fn tag(x) = x + 1
        }

        @sideEffects(Pure) fn pureCalc(x: Int) -> Int = doublePure(x)
        where {
            // Unannotated inside @sideEffects(Pure) inherits @sideEffects(Pure)
            fn doublePure(v) = v * 2
        }

        fn main() {
            // Unannotated helper inside main inherits all effects
            greet()
            logIt("hello")
            println(pureCalc(7))
        }
        where
            fn greet() { println("start") }
        """
        try await assertEqualAsync(try await runOutput(validSource), "start\nhello\n14\n")

        // Exceeding enclosing bound fails
        await assertCompileError("""
        @sideEffects(Pure) fn badPure(x: Int) -> Int = noisy(x)
        where {
            @sideEffects(IO.Console, Blocking) fn noisy(v: Int) -> Int {
                println(v)
                return v
            }
        }
        fn main() { println(badPure(1)) }
        """) { err in
            guard case .whereExceedsEnclosingEffects(let funcName, let enclosing, let declared, let allowed) = err.kind else {
                return XCTFail("Expected whereExceedsEnclosingEffects, got \(err)")
            }
            XCTAssertTrue(funcName.hasSuffix("noisy"), "funcName: \(funcName)")
            XCTAssertTrue(enclosing.hasSuffix("badPure"), "enclosing: \(enclosing)")
            XCTAssertEqual(declared, "IO.Console, Blocking")
            XCTAssertEqual(allowed, "Pure")
            XCTAssertNotNil(err.span)
        }

        // Unannotated helper calling println inside @sideEffects(Pure) function fails pure check
        await assertCompileError("""
        @sideEffects(Pure) fn badInherited(x: Int) -> Int = noisy(x)
        where {
            fn noisy(v: Int) -> Int {
                println(v)
                return v
            }
        }
        fn main() { println(badInherited(1)) }
        """) { err in
            guard case .pureViolation(let reason) = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
            XCTAssertTrue(reason.contains("IO.Console"), "reason: \(reason)")
            XCTAssertTrue(reason.contains("std.io.println"), "reason: \(reason)")
            XCTAssertNotNil(err.span)
        }
    }

    func testComptimeReflectAndREPL() async throws {
        let source = """
        comptime fn ctSquare(x: Int) -> Int = sq(x)
        where
            comptime fn sq(v) = v * v

        fn inspectWhereType() -> String {
            let s := Meta(v: 1)
            let name := comptime reflect.name(Meta)
            return name
        }
        where {
            struct Meta { v: Int }
        }

        fn main() {
            let a := comptime ctSquare(6)
            println(a)
            println(inspectWhereType())
        }
        """
        try await assertEqualAsync(try await runOutput(source), "36\ninspectWhereType.where.Meta\n")

        // REPL interaction across turns
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            fn quad(x: Int) -> Int = dbl(dbl(x))
            where
                fn dbl(v) = v * 2
            """,
            session: env
        )
        let (replOut, replVal) = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "println(quad(5))\nquad(5)",
            session: env
        )
        XCTAssertEqual(replOut, "20\n20\n")
        XCTAssertEqual(replVal, .int64(20))
    }
}
