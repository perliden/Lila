import XCTest
@testable import LilaCompiler

final class LilaResultTests: LilaTestCase {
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

    // MARK: - 1. Built-in Result<T, E>

    func testBuiltinResultAndOkErrWithoutDeclaration() async throws {
        let source = """
        alias IntResult = Result<Int, String>

        @sideEffects(IO.Console, Blocking)
        fn show(r: Result<Int, String>) {
            match r {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }

        comptime {
            let variants := reflect.variants(Result<Int, String>)
            if variants.count() != 2 {
                compileError("expected 2 variants on Result")
            }
            if variants[0].name() != "Ok" or variants[1].name() != "Err" {
                compileError("unexpected variant names")
            }
            if variants[0].fieldName(0) != "value" or variants[1].fieldName(0) != "error" {
                compileError("unexpected variant field names")
            }
        }

        fn main() {
            let r1: Result<Int, String> := Ok(42)
            let r2: Result<Int, String> := Err("bad")
            let r3 := Result<Int, String>.Ok(7)
            let r4: Result<Int, String> := Result.Err("q")
            let r5 := IntResult.Ok(99)
            show(r1)
            show(r2)
            show(r3)
            show(r4)
            show(r5)
            println(r1 == Result<Int, String>.Ok(42))
            println(r1 == r2)
            println(r1 != r2)
        }
        """
        let expected = """
        42
        bad
        7
        q
        99
        true
        false
        true

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    func testCannotRedefineBuiltinResult() async throws {
        await assertCompileError("""
        union Result = | A | B
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Result"))
        }

        await assertCompileError("""
        struct Result { x: Int }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Result"))
        }

        await assertCompileError("""
        let Result := 10
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotRedefineBuiltInType("Result"))
        }
    }

    // MARK: - 2. Coexistence with User Unions & Shadowing

    func testCoexistenceWithUserUnionsAndShadowing() async throws {
        let source = """
        union Outcome<T, E> =
            | Ok(value: T)
            | Err(error: E)

        fn makeOk() -> Result<Int, String> {
            return Ok(try Ok(12))
        }

        fn main() {
            let r: Result<Int, String> := Ok(10)
            let o: Outcome<Int, String> := Ok(20)
            let oq := Outcome<Int, String>.Err("oops")
            match r {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match o {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match oq {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match makeOk() {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "10\n20\noops\n12\n")

        // Unconstrained Ok when user Outcome<T, E> is also in scope is ambiguous
        await assertCompileError("""
        union Outcome<T, E> = | Ok(v: T) | Err(e: E)
        fn main() {
            let x := Ok(1)
        }
        """) { err in
            guard case .ambiguousVariant(let variant, let unions) = err.kind else {
                XCTFail("expected ambiguousVariant, got \(err)")
                return
            }
            XCTAssertEqual(variant, "Ok")
            XCTAssertEqual(unions.sorted(), ["Outcome", "Result"])
        }

        // struct Ok shadows Ok(...) constructor calls while Result.Ok still works
        let shadowed = """
        struct Ok { val: Int }
        fn main() {
            let s := Ok(val: 77)
            let r: Result<Int, String> := Result.Ok(88)
            println(s.val)
            match r {
                Result.Ok(v) => { println(v) }
                Result.Err(_) => { println(-1) }
            }
        }
        """
        try await assertEqualAsync(try await run(shadowed), "77\n88\n")
    }

    // MARK: - 3. Result<Void, E> Support

    func testResultVoidSuccess() async throws {
        let source = """
        @sideEffects(IO.Console, Blocking)
        fn validate(flag: Bool) -> Result<Void, String> {
            if not flag {
                return Err("validation failed")
            }
            println("validated")
            return Ok()
        }

        @sideEffects(IO.Console, Blocking)
        fn runAll(flag: Bool) -> Result<Int, String> {
            try validate(flag)
            let direct := Result<Void, String>.Ok()
            match direct {
                Ok() => { println("direct-ok") }
                Err(e) => { println(e) }
            }
            try Ok()
            return Ok(100)
        }

        comptime {
            let vs := reflect.variants(Result<Void, String>)
            if vs[0].fieldCount() != 0 {
                compileError("Ok on Result<Void, String> should have 0 fields")
            }
        }

        fn main() {
            match runAll(true) {
                Ok(n) => { println(n) }
                Err(e) => { println(e) }
            }
            match runAll(false) {
                Ok(n) => { println(n) }
                Err(e) => { println(e) }
            }
            let rVoid: Result<Void, String> := Ok
            match rVoid {
                Ok => { println("bare-ok") }
                Err(_) => { println("err") }
            }
            let rWild: Result<Void, String> := Result.Ok()
            match rWild {
                Ok(_) => { println("wild-ok") }
                Err(_) => { println("err") }
            }
        }
        """
        let expected = """
        validated
        direct-ok
        100
        validation failed
        bare-ok
        wild-ok

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    func testResultVoidErrors() async throws {
        await assertCompileError("""
        fn okVoid() -> Result<Void, String> { return Ok() }
        fn bad() -> Result<Int, String> {
            let x := try okVoid()
            return Ok(1)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .voidVariable("x"))
        }

        await assertCompileError("""
        fn bad() -> Result<Int, Void> { return Ok(1) }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "non-Void type", actual: "Void"))
        }

        await assertCompileError("""
        fn bad() -> Result<Void, Void> { return Ok() }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "non-Void type", actual: "Void"))
        }

        await assertCompileError("""
        fn bad() -> Result<Void, String> {
            return Result<Void, String>.Ok(1)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .argumentCountMismatch(expected: 0, actual: 1))
        }
    }

    // MARK: - 4. Try Propagation, Generics, Methods & Aliases

    func testTryPropagationAcrossChainsGenericsMethodsAndAliases() async throws {
        let source = """
        union AppError =
            | NotFound(id: Int)
            | InvalidInput(msg: String)

        alias AppRes<T> = Result<T, AppError>

        struct User { id: Int, score: Int }

        object Repo {
            public let bonus: Int

            public fn findUser(id: Int) -> Result<User, AppError> {
                if id <= 0 {
                    return Err(AppError.NotFound(id))
                }
                return Ok(User(id: id, score: id * 10 + self.bonus))
            }

            public mutating fn bump() {
                // Verify non-mutating call and result methods work together
            }
        }

        fn fetchScore(repo: Repo, id: Int) -> AppRes<Int> = Ok((try repo.findUser(id)).score)

        fn wrap<T, E>(v: T) -> Result<T, E> {
            return Ok(v)
        }

        fn compute(repo: Repo, id: Int) -> Result<Int, AppError> {
            fn innerAdjust(x: Int) -> Result<Int, AppError> {
                if x > 50 {
                    return Err(AppError.InvalidInput("too high"))
                }
                return Ok(x + 1)
            }
            let s := try fetchScore(repo, id)
            let w := try wrap(s)
            return innerAdjust(w)
        }

        fn main() {
            let repo := Repo(bonus: 5)
            for id in 0..7 {
                if id == 0 or id == 2 or id == 5 {
                    match compute(repo, id) {
                        Ok(val) => { println(val) }
                        Err(AppError.NotFound(missing)) => { println("not-found:" ++ "0") }
                        Err(AppError.InvalidInput(msg)) => { println("invalid:" ++ msg) }
                    }
                }
            }
        }
        """
        let expected = """
        not-found:0
        26
        invalid:too high

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    // MARK: - 5. Precedence, Nested `try`, & Inference

    func testTryPrecedenceAndContextualInference() async throws {
        let source = """
        struct Pair { a: Int, b: Int }

        fn okInt(x: Int) -> Result<Int, String> { return Ok(x) }
        fn errInt() -> Result<Int, String> { return Err("boom") }
        fn okBool(b: Bool) -> Result<Bool, String> { return Ok(b) }
        fn nested(failOuter: Bool, failInner: Bool) -> Result<Result<Int, String>, String> {
            if failOuter {
                return Err("outer")
            }
            if failInner {
                return Ok(Err("inner"))
            }
            return Ok(Ok(33))
        }
        fn pairRes() -> Result<Pair, String> { return Ok(Pair(a: 3, b: 4)) }
        fn sumTwo(x: Int, y: Int) -> Int { return x + y }

        fn evaluateAll(chooseErr: Bool) -> Result<Int, String> {
            let s := try okInt(10) + try okInt(20)
            let neg := -try okInt(5)
            let okFlag := not try okBool(false)
            let px := (try pairRes()).a
            let deeply := try try nested(false, false)
            let inferred := try Ok(42)
            let argsSum := sumTwo(try okInt(1), try okInt(2))
            if try okBool(okFlag) {
                if chooseErr {
                    let _bad := try errInt()
                }
            }
            return Ok(s + neg + px + deeply + inferred + argsSum)
        }

        fn testNestedErrs(outer: Bool) -> Result<Int, String> {
            return Ok(try try nested(outer, not outer))
        }

        fn main() {
            match evaluateAll(false) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match evaluateAll(true) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match testNestedErrs(true) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match testNestedErrs(false) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }
        """
        let expected = """
        106
        boom
        outer
        inner

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    // MARK: - 6. Compile-Time Error Diagnostics

    func testTryCompileErrors() async throws {
        // `try` is a reserved keyword
        assertParseError("fn main() { let try := 1 }", messageContaining: "'try' is a reserved keyword and cannot be used as variable name", expectedLine: 1, expectedColumn: 17, file: #filePath, line: #line)

        // `main` cannot return Result<...>
        await assertCompileError("""
        fn main() -> Result<Int, String> { return Ok(0) }
        """) { err in
            guard case .invalidEntryPoint = err.kind else {
                XCTFail("expected invalidEntryPoint, got \(err)")
                return
            }
        }

        // `try` inside `main`
        await assertCompileError("""
        fn f() -> Result<Int, String> { return Ok(1) }
        fn main() {
            let x := try f()
        }
        """) { err in
            XCTAssertEqual(err, .tryOutsideResultFunction(enclosingReturnType: "Void"))
        }

        // `try` inside non-Result function
        await assertCompileError("""
        fn f() -> Result<Int, String> { return Ok(1) }
        fn g() -> Int {
            return try f()
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .tryOutsideResultFunction(enclosingReturnType: "Int64"))
        }

        // `try` inside comptime block
        await assertCompileError("""
        comptime fn f() -> Result<Int, String> { return Ok(1) }
        fn helper() -> Result<Int, String> {
            comptime {
                let x := try f()
            }
            return Ok(1)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .tryOutsideResultFunction(enclosingReturnType: nil))
        }

        // `try` inside comptime expr
        await assertCompileError("""
        comptime fn f() -> Result<Int, String> { return Ok(1) }
        fn helper() -> Result<Int, String> {
            let x := comptime (try f())
            return Ok(x)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .tryOutsideResultFunction(enclosingReturnType: nil))
        }

        // `try` on non-Result expression
        await assertCompileError("""
        fn bad() -> Result<Int, String> {
            let x := try 42
            return Ok(x)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .tryNonResultOperand(actual: "Int64"))
        }

        // Incompatible error types
        await assertCompileError("""
        fn inner() -> Result<Int, Int> { return Err(404) }
        fn outer() -> Result<Int, String> {
            let x := try inner()
            return Ok(x)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .tryErrorTypeMismatch(expected: "String", actual: "Int64"))
        }
    }

    // MARK: - 7. @sideEffects(Pure), @sideEffects, & comptime fn

    func testPuritySideEffectsAndComptimeFuncWithTry() async throws {
        let validSource = """
        @sideEffects(Pure) fn pureHalf(n: Int) -> Result<Int, String> {
            if n < 0 {
                return Err("neg")
            }
            return Ok(n div 2)
        }

        @sideEffects(Pure) fn pureDoubleHalf(n: Int) -> Result<Int, String> {
            let h := try pureHalf(n)
            return Ok(h * 2)
        }

        comptime fn ctStep(x: Int) -> Result<Int, String> {
            if x == 0 {
                return Err("zero")
            }
            return Ok(100 div x)
        }

        comptime fn ctCompute(x: Int) -> Result<Int, String> {
            let a := try ctStep(x)
            let b := try ctStep(x - 1)
            return Ok(a + b)
        }

        comptime {
            match ctCompute(2) {
                Ok(v) => {
                    if v != 150 { compileError("expected 150") }
                }
                Err(e) => { compileError(e) }
            }
            match ctCompute(1) {
                Ok(_) => { compileError("expected Err") }
                Err(e) => {
                    if e != "zero" { compileError("expected zero") }
                }
            }
        }

        fn main() {
            let ctVal := comptime ctCompute(2)
            match ctVal {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match pureDoubleHalf(10) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match pureDoubleHalf(-1) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }
        """
        try await assertEqualAsync(try await run(validSource), "150\n10\nneg\n")

        await assertCompileError("""
        @sideEffects(IO.Console, Blocking)
        fn noisy() -> Result<Int, String> {
            println("hi")
            return Ok(1)
        }

        @sideEffects(Pure)
        fn badPure() -> Result<Int, String> {
            let x := try noisy()
            return Ok(x)
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }
    }

    // MARK: - 8. Pointers, Reverse Cleanup on Early Err, & Isolation

    func testPointerCleanupAndOwnershipWithTry() async throws {
        let cleanupSource = """
        struct Guard {
            id: Int
            deinit {
                println("deinit:" ++ id_str(self.id))
            }
        }

        @sideEffects(Contained)
        fn id_str(n: Int) -> String {
            if n == 1 { return "1" }
            if n == 2 { return "2" }
            if n == 3 { return "3" }
            return "other"
        }

        @sideEffects(Contained)
        fn fail() -> Result<Int, String> {
            return Err("abort")
        }

        @sideEffects(Contained)
        fn takeGuardAndFail(g: Guard, n: Int) -> Int {
            return n
        }

        @sideEffects(IO.Console, Blocking)
        fn runEarlyExit() -> Result<Int, String> {
            let g1 := Guard(id: 1)
            if true {
                let g2 := Guard(id: 2)
                let res := takeGuardAndFail(Guard(id: 3), try fail())
                return Ok(res)
            }
            return Ok(0)
        }

        fn main() {
            match runEarlyExit() {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }
        """
        let expectedCleanup = """
        deinit:3
        deinit:2
        deinit:1
        abort

        """
        try await assertEqualAsync(try await run(cleanupSource), expectedCleanup)

        // Cannot copy non-copyable Result<single const ptr, E> from an addressable variable via `try r`
        await assertCompileError("""
        struct Data { x: Int }
        fn consume(r: Result<single const ptr Data, String>) -> Result<Int, String> {
            let p := try r
            return Ok(1)
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                XCTFail("expected pointerError, got \(err)")
                return
            }
            XCTAssertFalse(msg.isEmpty)
        }

        // Moving single const ptr out of a Result returned by a non-addressable call succeeds
        let singlePtrSuccess = """
        struct Data {
            x: Int
            deinit {
                println("freed")
            }
        }
        fn makeOkPtr() -> Result<single const ptr Data, String> {
            return Ok(Data(x: 55))
        }
        fn extract() -> Result<Int, String> {
            let p := try makeOkPtr()
            return Ok(p.x)
        }
        fn main() {
            match extract() {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }
        """
        try await assertEqualAsync(try await run(singlePtrSuccess), "freed\n55\n")

        // Isolated field cannot escape via `try`
        await assertCompileError("""
        object Vault {
            isolated let secret: Result<single const ptr Int, String> := Ok(42)

            public fn leak() -> Result<single const ptr Int, String> {
                let r := try self.secret
                return Ok(take r)
            }
        }
        fn main() {}
        """) { err in
            guard case .isolationError = err.kind else {
                XCTFail("expected isolationError, got \(err)")
                return
            }
        }
    }

    // MARK: - 9. Modules & REPL

    func testModulesVisibilityAndREPL() async throws {
        let mod = LilaSourceFile(name: "errors.lila", source: """
        module Errors

        public union ParseErr =
            | Empty
            | BadToken

        public fn parseNum(ok: Bool) -> Result<Int, ParseErr> {
            if not ok {
                return Err(ParseErr.BadToken)
            }
            return Ok(77)
        }
        """)
        let main = LilaSourceFile(name: "main.lila", source: """
        open Errors

        fn work(ok: Bool) -> Result<Int, ParseErr> {
            let n := try parseNum(ok)
            return Ok(n + 3)
        }

        fn main() {
            match work(true) {
                Ok(v) => { println(v) }
                Err(BadToken) => { println("bad-token") }
                Err(Empty) => { println("empty") }
            }
            match work(false) {
                Ok(v) => { println(v) }
                Err(BadToken) => { println("bad-token") }
                Err(Empty) => { println("empty") }
            }
        }
        """)
        let output = try await LilaRunner.runAndCaptureOutput(files: [mod, main])
        await assertEqualAsync(output, "80\nbad-token\n")

        // Cannot declare a module named Result
        let modResult = LilaSourceFile(name: "res.lila", source: """
        module Result
        public fn f() -> Int = 1
        """)
        let okMain = LilaSourceFile(name: "main.lila", source: "fn main() {}")
        await assertThrowsAsync(
            try await LilaRunner.runAndCaptureOutput(files: [modResult, okMain])
        ) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInType("Result"))
        }

        // Public function exposing a private error type via Result<Int, PrivateErr>
        let leakMod = LilaSourceFile(name: "leak.lila", source: """
        module Leak

        struct SecretErr { code: Int }

        public fn expose() -> Result<Int, SecretErr> {
            return Ok(1)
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
            fn step(x: Int) -> Result<Int, String> {
                if x < 0 { return Err("neg") }
                return Ok(x + 1)
            }
            fn pipeline(x: Int) -> Result<Int, String> {
                let a := try step(x)
                return Ok(try step(a))
            }
            """,
            session: env
        )
        let replOut = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            match pipeline(10) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            match pipeline(-1) {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
            """,
            session: env
        )
        await assertEqualAsync(replOut.output, "12\nneg\n")

        // Top-level `try` in the REPL is disallowed
        await assertThrowsAsync(
            try await LilaRunner.runInteractiveAndCaptureOutput(
                source: "let bad := try step(1)",
                session: env
            )
        ) { err in
            XCTAssertEqual(err as? LilaCompileError, .tryOutsideResultFunction(enclosingReturnType: nil))
        }
    }
}
