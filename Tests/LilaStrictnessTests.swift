import XCTest
@testable import LilaCompiler

final class LilaStrictnessTests: LilaTestCase {
    private func run(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureOutputWithWarnings(source: source, strictness: strictness)
    }

    private func runFiles(
        _ files: [LilaSourceFile],
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureOutputWithWarnings(files: files, strictness: strictness)
    }

    private func check(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy
    ) throws -> [LilaCompileWarning] {
        try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            strictness: strictness
        )
    }

    private func checkFiles(
        _ files: [LilaSourceFile],
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) throws -> [LilaCompileWarning] {
        try LilaRunner.checkOnlyWithWarnings(
            files: files,
            stdlibPath: stdlibPath,
            strictness: strictness
        )
    }

    private func assertCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        do {
            _ = try await run(source, strictness: strictness)
            XCTFail("Expected LilaCompileError", file: file, line: line)
        } catch let error as LilaCompileError {
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertCheckError(
        _ files: [LilaSourceFile],
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) {
        do {
            _ = try checkFiles(files, strictness: strictness)
            XCTFail("Expected LilaCompileError", file: file, line: line)
        } catch let error as LilaCompileError {
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. Rule 1: unusedLocal

    func testUnusedLocalMatrixAndSuppressions() async throws {
        let unusedSrc = """
        @sideEffects(IO.Console, Blocking)
        fn main() {
            let x := 10
            var y := 20
            y := 30
            for i in 0..2 {
                let _ignored := 1
            }
            println("ok")
        }
        """

        // Easy: warnings for x, y, i (not _ignored)
        let (_, begWarnings) = try await run(unusedSrc, strictness: .easy)
        XCTAssertTrue(begWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'x'") })
        XCTAssertTrue(begWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'y'") })
        XCTAssertTrue(begWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'i'") })
        XCTAssertFalse(begWarnings.contains { $0.description.contains("_ignored") })

        // Moderate: warnings for unusedLocal (not redundant unnecessaryMutability on unread y)
        let (_, strictWarnings) = try await run(unusedSrc, strictness: .moderate)
        XCTAssertTrue(strictWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'y'") })
        XCTAssertFalse(strictWarnings.contains { $0.description.contains("[unnecessaryMutability]") && $0.description.contains("'y'") })

        // Laborious: compile error
        await assertCompileError(unusedSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unusedLocal]"), "got: \(err.description)")
        }

        // Wildcard `_`, `_prefix`, match binding usage, and entry globals exempt from unusedLocal
        let cleanSrc = """
        @strictness(laborious)
        let entryGlobal := 99

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let _ := 123
            let _unusedPrefix := 456
            let opt: Optional<Int> := Some(7)
            match opt {
                Some(v) => { println(v) }
                None => { println(0) }
            }
        }
        """
        let (out, warnings) = try await run(cleanSrc)
        XCTAssertEqual(out, "7\n")
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")

        // Unused match pattern binding triggers unusedLocal
        let unusedMatchBindingSrc = """
        fn main() {
            let opt: Optional<Int> := Some(7)
            match opt {
                Some(v) => {}
                None => {}
            }
        }
        """
        await assertCompileError(unusedMatchBindingSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unusedLocal]") && err.description.contains("'v'"))
        }
    }

    // MARK: - 2. Rule 2: discardedResult

    func testDiscardedResultMatrix() async throws {
        let src = """
        @sideEffects(Pure)
        fn work() -> Result<Int, String> {
            return Ok(1)
        }

        fn main() {
            work()
        }
        """
        let (_, begWarnings) = try await run(src, strictness: .easy)
        XCTAssertEqual(begWarnings.count, 1)
        XCTAssertTrue(begWarnings[0].description.contains("[discardedResult]"))

        let (_, strictWarnings) = try await run(src, strictness: .moderate)
        XCTAssertEqual(strictWarnings.count, 1)
        XCTAssertTrue(strictWarnings[0].description.contains("[discardedResult]"))

        await assertCompileError(src, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[discardedResult]"), "got: \(err.description)")
        }

        // `let _ := work()` silences discardedResult in easy and strict; `try` does not warn
        let silencedSrc = """
        @sideEffects(Pure)
        fn work() -> Result<Void, String> {
            return Ok
        }
        @sideEffects(Pure)
        fn caller() -> Result<Void, String> {
            try work()
            let _ := work()
            return Ok
        }
        fn main() {
            let _ := caller()
        }
        """
        let (_, bw) = try await run(silencedSrc, strictness: .easy)
        XCTAssertTrue(bw.isEmpty, "unexpected warnings: \(bw)")
        let (_, sw) = try await run(silencedSrc, strictness: .moderate)
        XCTAssertTrue(sw.isEmpty, "unexpected warnings: \(sw)")
    }

    // MARK: - 3. Rule 3: unusedParameter

    func testUnusedParameterMatrixAndExemptions() async throws {
        let src = """
        @sideEffects(IO.Console, Blocking)
        fn greet(name: String, extra: Int) {
            println(name)
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            greet("Lila", 42)
        }
        """
        let (_, bw) = try await run(src, strictness: .easy)
        XCTAssertFalse(bw.contains { $0.description.contains("[unusedParameter]") })

        let (_, sw) = try await run(src, strictness: .moderate)
        XCTAssertTrue(sw.contains { $0.description.contains("[unusedParameter]") && $0.description.contains("'extra'") })

        await assertCompileError(src, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unusedParameter]") && err.description.contains("'extra'"))
        }

        // `_name` suppression, where helpers, object init/methods, and typespec abstract signatures exempt
        let exemptSrc = """
        @strictness(laborious)
        module api

        /// Greeter contract.
        public typespec Greeter = object {
            fn greet(who: String, context: Int)
        }

        /// Concrete greeter.
        @sideEffects(Contained)
        public object ConsoleGreeter implements Greeter {
            let prefix: String
            /// Init with prefix.
            public fn init(prefix: String, _unusedTag: Int) {
                self.prefix := prefix
            }
            /// Greet a person.
            public fn greet(who: String, _context: Int) {
                let _ := self.prefix
                helper(who, 0)
            }
            where
                fn helper(w: String, _unusedInWhere: Int) {
                    let _keep := w
                }
        }
        """
        let warnings = try checkFiles([LilaSourceFile(name: "api.lila", source: exemptSrc)])
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")

        // Unused parameter inside where helper must fail in laborious
        let badWhereParamSrc = """
        @strictness(laborious)
        fn f(x: Int) -> Int = h(x, 1)
        where
            fn h(a: Int, unusedB: Int) -> Int = a
        fn main() {}
        """
        await assertCompileError(badWhereParamSrc) { err in
            XCTAssertTrue(err.description.contains("[unusedParameter]") && err.description.contains("'unusedB'"))
        }
    }

    // MARK: - 4. Rule 4: unusedOpen

    func testUnusedOpenFormsAndPublicExemption() async throws {
        let modSrc = """
        /// Library module.
        module mathlib

        /// Double value.
        @sideEffects(Pure)
        public fn dbl(x: Int) -> Int = x * 2
        /// Triple value.
        @sideEffects(Pure)
        public fn trp(x: Int) -> Int = x * 3
        """

        let wholeUnusedEntry = """
        open mathlib
        fn main() {}
        """
        XCTAssertFalse(try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: wholeUnusedEntry),
        ], strictness: .easy).contains { $0.description.contains("[unusedOpen]") })

        let wholeStrict = try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: wholeUnusedEntry),
        ], strictness: .moderate)
        XCTAssertTrue(wholeStrict.contains { $0.description.contains("[unusedOpen]") })

        assertCheckError([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: wholeUnusedEntry),
        ], strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unusedOpen]"))
        }

        // Alias unused + selective partial unused
        let selectiveSrc = """
        open mathlib as M
        open mathlib { dbl, trp as tripleFn }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            println(dbl(3))
        }
        """
        let selWarnings = try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: selectiveSrc),
        ], strictness: .moderate)
        XCTAssertTrue(selWarnings.contains { $0.description.contains("[unusedOpen]") && $0.description.contains("M") })
        XCTAssertTrue(selWarnings.contains { $0.description.contains("[unusedOpen]") && $0.description.contains("tripleFn") })
        XCTAssertFalse(selWarnings.contains { $0.description.contains("[unusedOpen]") && $0.description.contains("'dbl'") })

        // `public open` is exempt
        let reexportMod = """
        @strictness(laborious)
        /// Facade module.
        module facade
        public open mathlib { dbl }
        """
        let facadeWarnings = try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "facade.lila", source: reexportMod),
        ])
        XCTAssertTrue(facadeWarnings.isEmpty, "unexpected warnings: \(facadeWarnings)")
    }

    // MARK: - 5. Rule 5: unnecessaryMutability

    func testUnnecessaryMutabilityVarsMethodsAndExemptions() async throws {
        // Local var never mutated + entry global var never mutated
        let unmutatedVarSrc = """
        var globalCounter := 10
        @sideEffects(IO.Console, Blocking, Globals)
        fn main() {
            var localX := 5
            println(localX + globalCounter)
        }
        """
        let (_, bw) = try await run(unmutatedVarSrc, strictness: .easy)
        XCTAssertFalse(bw.contains { $0.description.contains("[unnecessaryMutability]") })

        let (_, sw) = try await run(unmutatedVarSrc, strictness: .moderate)
        XCTAssertTrue(sw.contains { $0.description.contains("[unnecessaryMutability]") && $0.description.contains("'localX'") })
        XCTAssertTrue(sw.contains { $0.description.contains("[unnecessaryMutability]") && $0.description.contains("'globalCounter'") })

        await assertCompileError(unmutatedVarSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unnecessaryMutability]"))
        }

        // Valid mutations (reassignment, struct field mutation, mutating method, mut local borrow)
        let validMutSrc = """
        @strictness(laborious)
        struct Point { x: Int }
        @sideEffects(Contained)
        object Box {
            var v: Int
            public fn init(v: Int) { self.v := v }
            public mutating fn bump() {
                self.v := self.v + 1
            }
            public fn value() -> Int = self.v
        }
        @sideEffects(Contained)
        fn addOne(p: mut Point) {
            p.x := p.x + 1
        }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            var a := 1
            a := 2
            var pt := Point(x: 1)
            pt.x := 3
            var bx := Box(v: 4)
            bx.bump()
            var borrowed := Point(x: 9)
            addOne(mut borrowed)
            println(a + pt.x + bx.value() + borrowed.x)
        }
        """
        let (out, validWarnings) = try await run(validMutSrc)
        XCTAssertEqual(out, "20\n")
        XCTAssertTrue(validWarnings.isEmpty, "unexpected warnings: \(validWarnings)")

        // mutating fn not mutating self -> error in laborious
        let nonMutatingMethodSrc = """
        @sideEffects(Contained)
        object Reader {
            let n: Int
            public fn init(n: Int) { self.n := n }
            public mutating fn peek() -> Int {
                return self.n
            }
        }
        fn main() {}
        """
        await assertCompileError(nonMutatingMethodSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unnecessaryMutability]") && err.description.contains("peek"))
        }

        // Typespec requiring mutating fn exempts empty/non-mutating implementation
        let typespecExemptSrc = """
        @strictness(laborious)
        typespec Resettable = object {
            mutating fn reset()
        }
        @sideEffects(Contained)
        object NoopCounter implements Resettable {
            public let id: Int
            public fn init(id: Int) { self.id := id }
            public mutating fn reset() {
            }
        }
        fn main() {
            var c := NoopCounter(id: 1)
            c.reset()
        }
        """
        let (_, tsWarnings) = try await run(typespecExemptSrc)
        XCTAssertTrue(tsWarnings.isEmpty, "unexpected warnings: \(tsWarnings)")
    }

    // MARK: - 6. Rule 6: missingDocumentation & Lexical Edge Cases

    func testMissingDocumentationSyntaxAndExemptions() async throws {
        // Missing doc on public decls and public object members
        let missingSrc = """
        module docs_test
        public let PI := 3
        @sideEffects(Pure)
        public fn helper() -> Int = 1
        @sideEffects(Contained)
        public object Box {
            public var count: Int
            public fn init(count: Int) { self.count := count }
            public fn get() -> Int = self.count
        }
        """
        XCTAssertTrue(try checkFiles([LilaSourceFile(name: "docs_test.lila", source: missingSrc)], strictness: .easy).isEmpty)

        let strictWarnings = try checkFiles([LilaSourceFile(name: "docs_test.lila", source: missingSrc)], strictness: .moderate)
        XCTAssertGreaterThanOrEqual(strictWarnings.count, 6)
        XCTAssertTrue(strictWarnings.allSatisfy { $0.description.contains("[missingDocumentation]") })

        assertCheckError([LilaSourceFile(name: "docs_test.lila", source: missingSrc)], strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[missingDocumentation]"))
        }

        // Divider `////`, empty `/**/`, banner `/*** ... */`, whitespace-only doc `///   `,
        // and blank-line detachment MUST NOT count as doc comments
        for badDoc in [
            "//// Divider comment\npublic let X := 1",
            "/**/\npublic let X := 1",
            "/*** Banner comment */\npublic let X := 1",
            "///   \npublic let X := 1",
            "/**\n *   \n */\npublic let X := 1",
            "/// Detached by blank line\n\npublic let X := 1",
            "/// Detached by ordinary comment\n// ordinary\npublic let X := 1",
        ] {
            let modCode = "module bad_docs\n\(badDoc)\n"
            assertCheckError([LilaSourceFile(name: "bad.lila", source: modCode)], strictness: .laborious) { err in
                XCTAssertTrue(err.description.contains("[missingDocumentation]"), "failed for: \(badDoc), got: \(err)")
            }
        }

        // Valid ///, multi-line ///, /** ... */, doc before annotations, and all exemptions
        let goodSrc = """
        @strictness(laborious)
        // File-level module header does not require a doc comment
        module good_docs

        /// Multi-line doc comment
        /// preceding annotation and visibility.
        @sideEffects(Pure)
        public fn add(a: Int, b: Int) -> Int = helper(a, b)
        where
            fn helper(x: Int, y: Int) -> Int = x + y

        /**
         * Public struct (fields exempt).
         */
        public struct Pair {
            a: Int
            b: Int
        }

        /// Public union (variants exempt).
        public union Color =
            | Red
            | Green

        /// Public typespec (body items exempt).
        public typespec Named = object {
            fn name() -> String
        }

        /** Public object documenting public members only. */
        @sideEffects(Contained)
        public object Account {
            /// Current balance.
            public var balance: Int
            private let secret: Int

            /// Creates an account.
            public fn init(balance: Int) {
                self.balance := balance
                self.secret := 1
            }

            deinit {}

            /// Reads balance.
            public fn read() -> Int = self.balance + helper(self.secret)
            where
                fn helper(s: Int) -> Int = s

            private fn hidden() -> Int = self.secret
        }

        /// Public inline submodule.
        public module sub {
            /// Exported constant.
            public let VAL := 10
        }

        @sideEffects(Pure)
        private fn privateHelper() -> Int = 0
        """
        let goodWarnings = try checkFiles([LilaSourceFile(name: "good_docs.lila", source: goodSrc)])
        XCTAssertTrue(goodWarnings.isEmpty, "unexpected warnings: \(goodWarnings)")
    }

    // MARK: - 7. Rules 7 & 8: tryForbidden & unexaminedResult

    func testTryForbiddenAndUnexaminedResultInLaborious() async throws {
        // `try` allowed in easy/strict, forbidden in laborious
        let trySrc = """
        @sideEffects(Pure)
        fn inner() -> Result<Int, String> = Ok(10)
        @sideEffects(Pure)
        fn outer() -> Result<Int, String> {
            let x := try inner()
            return Ok(x + 1)
        }
        fn main() {
            let _ := outer()
        }
        """
        _ = try await run(trySrc, strictness: .easy)
        _ = try await run(trySrc, strictness: .moderate)
        await assertCompileError(trySrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[tryForbidden]"), "got: \(err.description)")
        }

        // Catch-all wildcard `_ =>` rejected in laborious (allowed in strict)
        let wildcardMatchSrc = """
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        @sideEffects(IO.Console, Blocking)
        fn main() {
            match f() {
                _ => { println("ignored") }
            }
        }
        """
        _ = try await run(wildcardMatchSrc, strictness: .moderate)
        await assertCompileError(wildcardMatchSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        // `let _ := f()` and `let _r := f()` rejected in laborious
        await assertCompileError("""
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        fn main() {
            let _ := f()
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        fn main() {
            let _r := f()
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        // Local Result variable unconsumed at scope exit, overwritten, or skipped on one branch / early return
        await assertCompileError("""
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        fn main() {
            let r := f()
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        fn main() {
            var r := f()
            r := f()
            match r {
                Ok(_) => {}
                Err(_) => {}
            }
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        @sideEffects(Pure)
        fn testCond(flag: Bool) {
            let r := f()
            if flag {
                match r {
                    Ok(_) => {}
                    Err(_) => {}
                }
            }
        }
        fn main() {}
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        @sideEffects(Pure)
        fn f() -> Result<Int, String> = Ok(1)
        @sideEffects(Pure)
        fn testEarly(flag: Bool) -> Int {
            let r := f()
            if flag {
                return 0
            }
            match r {
                Ok(v) => { return v }
                Err(_) => { return -1 }
            }
        }
        fn main() {}
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        // Accepted Result patterns in laborious: explicit Ok/Err, Ok(_)/Err(_), direct forwarding, helper transfer, all-branch examination
        let validLaboriousSrc = """
        @strictness(laborious)
        @sideEffects(Pure)
        fn produce(ok: Bool) -> Result<Int, String> {
            if ok {
                return Ok(21)
            }
            return Err("nope")
        }
        @sideEffects(Pure)
        fn forward(ok: Bool) -> Result<Int, String> = produce(ok)
        @sideEffects(Pure)
        fn unwrapOr(r: Result<Int, String>, fallback: Int) -> Int {
            match r {
                Ok(v) => { return v }
                Err(_) => { return fallback }
            }
        }
        @sideEffects(Pure)
        fn checkBothPaths(flag: Bool) -> Int {
            let r := produce(flag)
            if flag {
                return unwrapOr(r, 0)
            } else {
                match r {
                    Ok(v) => { return v }
                    Err(_) => { return -1 }
                }
            }
        }
        @sideEffects(Pure)
        fn checkAllExitingMatchArms(flag: Bool) -> Int {
            let r := produce(flag)
            match produce(not flag) {
                Ok(_) => { return unwrapOr(r, 0) }
                Err(_) => {
                    match r {
                        Ok(v) => { return v }
                        Err(_) => { return -2 }
                    }
                }
            }
        }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            match forward(true) {
                Ok(v) => { println(v) }
                Err(_) => { println(0) }
            }
            println(checkBothPaths(false))
            println(checkAllExitingMatchArms(false))
        }
        """
        let (out, warnings) = try await run(validLaboriousSrc)
        XCTAssertEqual(out, "21\n-1\n0\n")
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")
    }

    // MARK: - 7b. Unexamined Result Value Generations

    func testUnexaminedResultGenerationsAreReportedExactlyOnce() {
        let resultType = LilaType.generic(name: "Result", args: [.int64, .string])
        let env = LilaTypeEnv()

        // Overwriting the same (scopeDepth, name) Result key reports each value generation.
        var tracker = LilaStrictnessTracker()
        tracker.registerLocal(
            scopeDepth: 1,
            name: "r",
            isMutable: true,
            type: resultType,
            level: .laborious,
            trackUnexaminedResult: true
        )
        tracker.handleVariableOverwrite(
            scopeDepth: 1,
            name: "r",
            newType: resultType,
            rhsIsVariableTransfer: false,
            rhsExpr: .int64(0),
            level: .laborious,
            suppress: false,
            env: env
        )
        tracker.handleVariableOverwrite(
            scopeDepth: 1,
            name: "r",
            newType: resultType,
            rhsIsVariableTransfer: false,
            rhsExpr: .int64(0),
            level: .laborious,
            suppress: false,
            env: env
        )
        XCTAssertEqual(tracker.errors.count, 2, "each overwritten Result value must report exactly once")
        for error in tracker.errors {
            guard case .strictnessUnexaminedResult(let reason) = error.kind else {
                XCTFail("expected strictnessUnexaminedResult, got \(error)")
                continue
            }
            XCTAssertEqual(reason, "Result variable 'r' overwritten before being examined")
        }

        // Early-exit report and scope-exit finalize observe the same value generation and must
        // not emit a duplicate; a later binding at the same key is a fresh generation.
        var earlyExitTracker = LilaStrictnessTracker()
        earlyExitTracker.registerLocal(
            scopeDepth: 1,
            name: "r",
            isMutable: false,
            type: resultType,
            level: .laborious,
            trackUnexaminedResult: true
        )
        earlyExitTracker.checkEarlyExitUnexaminedResults(
            minScopeDepth: 1,
            excludingReturnedExpr: nil,
            env: env,
            suppress: false
        )
        XCTAssertEqual(earlyExitTracker.errors.count, 1)
        earlyExitTracker.finalizeScopes(atOrAbove: 1, suppress: false)
        XCTAssertEqual(earlyExitTracker.errors.count, 1, "finalize must not duplicate an early-exit report")

        earlyExitTracker.registerLocal(
            scopeDepth: 1,
            name: "r",
            isMutable: false,
            type: resultType,
            level: .laborious,
            trackUnexaminedResult: true
        )
        earlyExitTracker.checkEarlyExitUnexaminedResults(
            minScopeDepth: 1,
            excludingReturnedExpr: nil,
            env: env,
            suppress: false
        )
        earlyExitTracker.finalizeScopes(atOrAbove: 1, suppress: false)
        XCTAssertEqual(earlyExitTracker.errors.count, 2, "a rebound Result value must report even after the prior binding finalized")

        // Flow snapshots restore the exact value generation, preserving report markers across
        // branch/loop restores.
        var branchTracker = LilaStrictnessTracker()
        branchTracker.registerLocal(
            scopeDepth: 1,
            name: "r",
            isMutable: true,
            type: resultType,
            level: .laborious,
            trackUnexaminedResult: true
        )
        let baseline = branchTracker.snapshotUnexaminedResults()
        branchTracker.handleVariableOverwrite(
            scopeDepth: 1,
            name: "r",
            newType: resultType,
            rhsIsVariableTransfer: false,
            rhsExpr: .int64(0),
            level: .laborious,
            suppress: false,
            env: env
        )
        XCTAssertEqual(branchTracker.errors.count, 1)
        branchTracker.markResultConsumed(scopeDepth: 1, name: "r")
        branchTracker.restoreUnexaminedResults(baseline)
        branchTracker.finalizeScopes(atOrAbove: 1, suppress: false)
        XCTAssertEqual(branchTracker.errors.count, 1, "restored value generation must not re-report")
    }

    // MARK: - 8. Scoping, Precedence, Multi-file, std, Syntax Errors & Identifier Compatibility

    func testScopingPrecedenceAndGradualAdoption() async throws {
        // File-level `@strictness(laborious)` overrides CLI `--strictness=easy`,
        // while inline `@strictness(easy) module` overrides outer `laborious` AND vice versa.
        let libFile = LilaSourceFile(name: "lib.lila", source: """
        @strictness(laborious)
        /// Core math module.
        module core

        /// Adds two numbers.
        @sideEffects(Pure)
        public fn add(a: Int, b: Int) -> Int = a + b

        /// Legacy helper submodule allowed to opt down.
        @strictness(easy)
        public module legacy {
            public fn oldHelper(unusedParam: Int) -> Int = 5
        }
        """)

        let entryFile = LilaSourceFile(name: "main.lila", source: """
        open core
        open core.legacy

        fn main() {
            let x := add(2, 3)
            let y := oldHelper(9)
            println(x + y)
        }
        """)

        let (out, warnings) = try await runFiles([libFile, entryFile], strictness: .easy)
        XCTAssertEqual(out, "10\n")
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")

        // Multi-file logical module: sibling files in same module keep independent file-level strictness
        let partA = LilaSourceFile(name: "part_a.lila", source: """
        @strictness(laborious)
        module split_mod

        /// Documented function A.
        @sideEffects(Pure)
        public fn fnA() -> Int = 4
        """)
        let partB = LilaSourceFile(name: "part_b.lila", source: """
        @strictness(easy)
        module split_mod

        public fn fnB(unused: Int) -> Int = 6
        """)
        let splitMain = LilaSourceFile(name: "main.lila", source: """
        open split_mod
        fn main() {
            println(fnA() + fnB(0))
        }
        """)
        let (splitOut, splitWarnings) = try await runFiles([partA, partB, splitMain], strictness: .easy)
        XCTAssertEqual(splitOut, "10\n")
        XCTAssertTrue(splitWarnings.isEmpty, "unexpected warnings: \(splitWarnings)")

        // Implicit stdlib ignores user `--strictness=laborious`
        let tmpStdDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lila-strictness-std-\(UUID().uuidString)")
        let stdPreludeDir = tmpStdDir.appendingPathComponent("std/prelude")
        try FileManager.default.createDirectory(at: stdPreludeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpStdDir) }
        let stdPath = stdPreludeDir.appendingPathComponent("prelude.lila")
        let stdSource = """
        module std.prelude
        /// Prints a value followed by a newline.
        @sideEffects(IO.Console, Blocking)
        public fn println<T>(value: T) -> Void {
            __ioWriteLine(__formatValue<T>(value))
        }
        public fn stdHelper(unusedStdParam: Int) -> Int = 11
        """
        try stdSource.write(to: stdPath, atomically: true, encoding: .utf8)

        let stdFile = LilaSourceFile(name: "prelude.lila", source: stdSource, filePath: stdPath.path)
        let userFile = LilaSourceFile(
            name: "main.lila",
            source: """
            fn main() {
                println(stdHelper(1))
            }
            """,
            filePath: tmpStdDir.deletingLastPathComponent().appendingPathComponent("main.lila").path
        )
        let userWarnings = try checkFiles([userFile], stdlibPath: tmpStdDir.path, strictness: .laborious)
        XCTAssertTrue(userWarnings.isEmpty, "implicit stdlib should ignore --strictness=laborious, got: \(userWarnings)")

        // Explicitly checking a stdlib file obeys --strictness=laborious
        do {
            _ = try checkFiles([stdFile], stdlibPath: tmpStdDir.path, strictness: .laborious)
            XCTFail("Expected explicitly checked stdlib file to fail under --strictness=laborious")
        } catch let err as LilaCompileError {
            XCTAssertTrue(err.description.contains("[missingDocumentation]") || err.description.contains("[unusedParameter]"))
        }
    }

    func testStrictnessParseAndPlacementErrorsAndIdentifierUsage() async throws {
        let parseRejected: [(source: String, message: String, line: Int, column: Int)] = [
            ("@strictness(rigorous)\nfn main() {}", "unknown strictness level 'rigorous'", 1, 13),
            ("@strictness(beginner)\nfn main() {}", "unknown strictness level 'beginner'", 1, 13),
            ("@strictness(strict)\nfn main() {}", "unknown strictness level 'strict'", 1, 13),
            ("@strictness()\nfn main() {}", "expected strictness level ('easy', 'moderate', or 'laborious')", 1, 13),
            ("@strictness(moderate)\n@strictness(laborious)\nmodule m", "duplicate '@strictness' annotation", 2, 1),
        ]
        for item in parseRejected {
            assertParseError(
                item.source,
                messageContaining: item.message,
                expectedLine: item.line,
                expectedColumn: item.column,
                file: #filePath,
                line: #line
            )
        }
        let placementRejected: [(source: String, message: String)] = [
            ("module foo\n@strictness(laborious)\nfn main() {}", "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"),
            ("let x := 1\n@strictness(laborious)\nfn main() {}", "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"),
            ("@strictness(moderate) fn f() {}\nfn main() {}", "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"),
            ("fn f() {\n    @strictness(moderate)\n    let x := 1\n}\nfn main() {}", "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"),
        ]
        for item in placementRejected {
            XCTAssertThrowsError(try parseLila(source: item.source)) { error in
                guard let compileErr = error as? LilaCompileError,
                  case .strictnessNotAllowed(let message) = compileErr.kind else {
                    return XCTFail("Expected strictnessNotAllowed, got \(error)")
                }
                XCTAssertEqual(message, item.message)
            }
        }

        // `strictness` remains valid as an ordinary variable, function, and module name
        let identSrc = """
        module strictness
        @sideEffects(Pure)
        public fn getStrictness(strictness: Int) -> Int = strictness + 1
        """
        let mainSrc = """
        open strictness
        @sideEffects(IO.Console, Blocking)
        fn main() {
            let strictness := getStrictness(41)
            println(strictness)
        }
        """
        let (out, _) = try await runFiles([
            LilaSourceFile(name: "strictness.lila", source: identSrc),
            LilaSourceFile(name: "main.lila", source: mainSrc),
        ])
        XCTAssertEqual(out, "42\n")
    }

    // MARK: - 9. REPL & CLI Integration

    func testREPLStrictnessAndDirectiveRules() async throws {
        final class Collector: @unchecked Sendable {
            var items: [LilaCompileWarning] = []
        }
        let env = LilaREPLSession()
        let warnings = Collector()
        let repl = LilaRunner(strictness: .easy, warningHandler: { w in
            warnings.items.append(w)
        })

        // Beginner turn: unused parameter allowed
        _ = try await repl.runInteractive(source: "fn f(unused: Int) -> Int = 1", session: env, strictness: .easy)
        XCTAssertFalse(warnings.items.contains { $0.description.contains("[unusedParameter]") })

        // Switch to strict: unused parameter warns
        _ = try await repl.runInteractive(source: "fn g(unused: Int) -> Int = 2", session: env, strictness: .moderate)
        XCTAssertTrue(warnings.items.contains { $0.description.contains("[unusedParameter]") && $0.description.contains("'unused'") })

        // Top-level @strictness rejected in REPL
        do {
            _ = try await repl.runInteractive(source: "@strictness(laborious)", session: env, strictness: .easy)
            XCTFail("Expected top-level @strictness directive to fail in REPL")
        } catch let err as LilaCompileError {
            XCTAssertTrue(err.description.contains("@strictness"), "got: \(err)")
        }

        // Inline `@strictness(...) module` works in REPL
        do {
            _ = try await repl.runInteractive(source: """
            @strictness(laborious)
            module repl_strict {
                public fn bad(u: Int) -> Int = 1
            }
            """, session: env, strictness: .easy)
            XCTFail("Expected missingDocumentation error inside laborious REPL inline module")
        } catch let err as LilaCompileError {
            XCTAssertTrue(err.description.contains("[missingDocumentation]"), "got: \(err)")
        }
    }

    func testCLIBinaryFlagsAndREPLCommands() throws {
        let binaryPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/lila").path
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
            return
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lila-strictness-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcFile = tmpDir.appendingPathComponent("sample.lila")
        try """
        @sideEffects(Pure)
        fn checkUnusedParam(p: Int) -> Int = 7
        fn main() {
            println(checkUnusedParam(1))
        }
        """.write(to: srcFile, atomically: true, encoding: .utf8)

        func runCLI(_ args: [String], stdin: String? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binaryPath)
            proc.arguments = args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            if let stdin {
                let inPipe = Pipe()
                proc.standardInput = inPipe
                inPipe.fileHandleForWriting.write(Data(stdin.utf8))
                try? inPipe.fileHandleForWriting.close()
            }
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, out, err)
        }

        // `--strictness=moderate`: exits 0 and prints warning to stderr
        let strictRes = try runCLI(["check", "--strictness=moderate", srcFile.path])
        XCTAssertEqual(strictRes.status, 0, "stderr: \(strictRes.stderr)")
        XCTAssertTrue(strictRes.stderr.contains("Warning: [unusedParameter]"), "stderr: \(strictRes.stderr)")

        // `--strictness=laborious`: exits non-zero with compile error
        let labRes = try runCLI(["check", "--strictness=laborious", srcFile.path])
        XCTAssertNotEqual(labRes.status, 0)
        XCTAssertTrue(labRes.stderr.contains("[unusedParameter]"), "stderr: \(labRes.stderr)")

        // Invalid `--strictness=bogus` and removed names `--strictness=beginner` / `--strictness=strict`: exit non-zero
        for oldOrBad in ["bogus", "beginner", "strict"] {
            let badFlagRes = try runCLI(["check", "--strictness=\(oldOrBad)", srcFile.path])
            XCTAssertNotEqual(badFlagRes.status, 0)
            XCTAssertTrue(badFlagRes.stderr.contains("unknown strictness level"))
        }

        // Retired `--backend=tree-walk` flag is rejected as unknown option
        let retiredBackendRes = try runCLI(["check", "--backend=tree-walk", srcFile.path])
        XCTAssertNotEqual(retiredBackendRes.status, 0)
        XCTAssertTrue(retiredBackendRes.stderr.contains("unknown option"))

        // REPL `:strictness` and `:strictness laborious`
        let replRes = try runCLI([], stdin: ":strictness\n:strictness laborious\n@sideEffects(Pure) fn u(a: Int) -> Int = 1\nexit\n")
        XCTAssertTrue(replRes.stdout.contains("Strictness: easy"), "stdout: \(replRes.stdout)")
        XCTAssertTrue(replRes.stdout.contains("Strictness set to laborious"), "stdout: \(replRes.stdout)")
        XCTAssertTrue(replRes.stderr.contains("[unusedParameter]"), "stderr: \(replRes.stderr)")
    }

    // MARK: - 10. Newtype Conversions Across Strictness Levels

    func testNewtypeImplicitAndExplicitConversionsAcrossStrictnessLevels() async throws {
        let implicitBidirectionalSrc = """
        newtype Customer = Int

        @sideEffects(Pure)
        fn greetCustomer(c: Customer) -> Int {
            let raw: Int := c
            return raw + 1
        }

        @sideEffects(Pure)
        fn makeCustomer(id: Int) -> Customer {
            return id
        }

        @sideEffects(Pure)
        fn singleExprWrap(id: Int) -> Customer = id
        @sideEffects(Pure)
        fn singleExprUnwrap(c: Customer) -> Int = c

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let c1: Customer := 100
            let c2 := makeCustomer(200)
            let c3 := singleExprWrap(300)
            let raw1: Int := c1
            var raw2: Int := 0
            raw2 := c2
            let sum := greetCustomer(10) + raw1 + raw2 + singleExprUnwrap(c3)
            println(sum)
        }
        """

        // Easy: implicit conversions succeed silently
        do {
            let (out, warnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(
                source: implicitBidirectionalSrc,
                strictness: .easy
            )
            XCTAssertEqual(out, "611\n")
            XCTAssertTrue(warnings.isEmpty, "unexpected warnings in easy: \(warnings)")
        }

        // Moderate: implicit conversions succeed with [implicitNewtypeConversion] warnings
        do {
            let (out, warnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(
                source: implicitBidirectionalSrc,
                strictness: .moderate
            )
            XCTAssertEqual(out, "611\n")
            XCTAssertFalse(warnings.isEmpty, "expected warnings in moderate")
            XCTAssertTrue(
                warnings.allSatisfy { $0.description.contains("[implicitNewtypeConversion]") },
                "unexpected warnings in moderate: \(warnings)"
            )
        }

        // Laborious: implicit conversion produces compile error
        await assertCompileError(implicitBidirectionalSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[implicitNewtypeConversion]"), "got: \(err.description)")
        }

        // Explicit conversions succeed with zero warnings at all three levels
        let explicitSrc = """
        newtype Customer = Int

        @sideEffects(Pure)
        fn greetCustomer(c: Customer) -> Int {
            let raw: Int := Int(c)
            return raw + 1
        }

        @sideEffects(Pure)
        fn makeCustomer(id: Int) -> Customer {
            return Customer(id)
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let id: Int := 123
            let customer: Customer := Customer(id)
            let raw: Int := Int(customer)
            let fromFn := makeCustomer(10)
            println(greetCustomer(fromFn) + raw)
        }
        """
        for level in [LilaStrictnessLevel.easy, .moderate, .laborious] {
            let (out, warnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(
                source: explicitSrc,
                strictness: level
            )
            XCTAssertEqual(out, "134\n")
            XCTAssertTrue(warnings.isEmpty, "unexpected warnings at \(level): \(warnings)")
        }
    }

    func testNewtypeContextualSitesConditionsAndConstructorsAcrossStrictnessLevels() async throws {
        let contextualSrc = """
        newtype Flag = Bool
        newtype SmallId = Int32
        newtype Name = String
        newtype IntList = Array<Int>

        struct Box {
            id: SmallId
            flag: Flag
        }

        union Wrapper =
            | Val(value: SmallId)

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let f: Flag := true
            var count: Int := 0
            if f {
                count := count + 1
            }
            var keep: Flag := false
            while keep {
                count := count + 10
            }
            let b := Box(id: 42, flag: f)
            let w := Val(7)
            let list: IntList := [1, 2, 3]
            let rawList: Array<Int> := list
            let msg: Name := "ok"
            println(msg)
            println(Int32(b.id))
            println(rawList.count())
            println(count)
            match w {
                Val(v) => { println(Int32(v)) }
            }
        }
        """

        let (easyOut, easyWarnings) = try await run(contextualSrc, strictness: .easy)
        XCTAssertEqual(easyOut, "ok\n42\n3\n1\n7\n")
        XCTAssertTrue(easyWarnings.isEmpty, "unexpected warnings in easy: \(easyWarnings)")

        let (modOut, modWarnings) = try await run(contextualSrc, strictness: .moderate)
        XCTAssertEqual(modOut, "ok\n42\n3\n1\n7\n")
        XCTAssertTrue(modWarnings.contains { $0.description.contains("[implicitNewtypeConversion]") })

        await assertCompileError(contextualSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[implicitNewtypeConversion]"), "got: \(err.description)")
        }
    }

    func testUnrelatedAndNestedNewtypesRemainRestrictedAtAllStrictnessLevels() async throws {
        // Unrelated newtypes never convert implicitly, even at easy
        let unrelatedAssign = """
        newtype CustomerId = Int
        newtype ProductId = Int
        fn main() {
            let customer: CustomerId := CustomerId(123)
            let product: ProductId := customer
        }
        """
        for level in [LilaStrictnessLevel.easy, .moderate, .laborious] {
            await assertCompileError(unrelatedAssign, strictness: level) { err in
                XCTAssertEqual(err, .typeMismatch(expected: "ProductId", actual: "CustomerId"))
            }
        }

        // Passing unrelated newtype to function expecting another newtype fails at easy
        let unrelatedArg = """
        newtype CustomerId = Int
        newtype ProductId = Int
        fn takeProduct(p: ProductId) {}
        fn main() {
            let customer := CustomerId(123)
            takeProduct(customer)
        }
        """
        await assertCompileError(unrelatedArg, strictness: .easy) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "ProductId", actual: "CustomerId"))
        }

        // Explicit unwrap + rewrap works cleanly at all levels
        let explicitRoundTrip = """
        newtype CustomerId = Int
        newtype ProductId = Int
        @sideEffects(IO.Console, Blocking)
        fn main() {
            let customer: CustomerId := CustomerId(123)
            let product: ProductId := ProductId(Int(customer))
            println(Int(product))
        }
        """
        for level in [LilaStrictnessLevel.easy, .moderate, .laborious] {
            let (out, warnings) = try await run(explicitRoundTrip, strictness: level)
            XCTAssertEqual(out, "123\n")
            XCTAssertTrue(warnings.isEmpty, "unexpected warnings at \(level): \(warnings)")
        }

        // Multi-step nested newtypes are NOT implicitly convertible (immediate underlying only)
        let multiStepWrap = """
        newtype CustomerId = Int
        newtype SpecialCustomerId = CustomerId
        fn main() {
            let s: SpecialCustomerId := 42
        }
        """
        await assertCompileError(multiStepWrap, strictness: .easy) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "SpecialCustomerId", actual: "Int64"))
        }

        let multiStepUnwrap = """
        newtype CustomerId = Int
        newtype SpecialCustomerId = CustomerId
        fn main() {
            let s := SpecialCustomerId(42)
            let x: Int := s
        }
        """
        await assertCompileError(multiStepUnwrap, strictness: .easy) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "Int64", actual: "SpecialCustomerId"))
        }

        // Single-step nested newtype conversion (CustomerId <-> SpecialCustomerId) follows strictness rules
        let singleStepNested = """
        newtype CustomerId = Int
        newtype SpecialCustomerId = CustomerId
        @sideEffects(IO.Console, Blocking)
        fn main() {
            let base := CustomerId(42)
            let special: SpecialCustomerId := base
            let back: CustomerId := special
            println(Int(back))
        }
        """
        let (singleOut, singleEasyW) = try await run(singleStepNested, strictness: .easy)
        XCTAssertEqual(singleOut, "42\n")
        XCTAssertTrue(singleEasyW.isEmpty, "unexpected warnings: \(singleEasyW)")

        let (_, singleModW) = try await run(singleStepNested, strictness: .moderate)
        XCTAssertEqual(singleModW.count, 2)
        XCTAssertTrue(singleModW.allSatisfy { $0.description.contains("[implicitNewtypeConversion]") })

        await assertCompileError(singleStepNested, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[implicitNewtypeConversion]"))
        }
    }

    func testNewtypeStrictnessScopingAndPointerSafetyPreserved() async throws {
        // Inline module strictness overrides file strictness for newtype conversions
        let scopedSrc = """
        @strictness(laborious)
        module app

        @strictness(easy)
        public module legacy {
            public newtype LegacyId = Int
            public fn wrap(x: Int) -> LegacyId = x
        }

        /// Transition module.
        @strictness(moderate)
        public module transition {
            /// Transition ID.
            public newtype TransId = Int
            /// Wraps implicitly with warning in moderate.
            @sideEffects(Pure)
            public fn wrapWarn(x: Int) -> TransId = x
        }
        """
        let entrySrc = """
        @strictness(laborious)
        open app.legacy
        open app.transition

        fn main() {
            let a := wrap(10)
            let b := wrapWarn(20)
            println(Int(a) + Int(b))
        }
        """
        let (out, warnings) = try await runFiles([
            LilaSourceFile(name: "app.lila", source: scopedSrc),
            LilaSourceFile(name: "main.lila", source: entrySrc),
        ])
        XCTAssertEqual(out, "30\n")
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].description.contains("[implicitNewtypeConversion]"))

        // Isolation & pointer ownership safety still enforced on implicit newtype conversions at `easy`
        let isolatedWrap = """
        struct Data { v: Int }
        newtype SecretData = single mut ptr Data
        object Holder {
            isolated var data: single mut ptr Data
            public fn wrap() -> SecretData {
                return self.data
            }
        }
        fn main() {}
        """
        await assertCompileError(isolatedWrap, strictness: .easy) { err in
            XCTAssertTrue(err.description.contains("isolated"), "got: \(err.description)")
        }

        let singlePtrTakeRequired = """
        struct Item { v: Int }
        newtype OwnedItem = single const ptr Item
        fn consume(take p: single const ptr Item) {}
        fn main() {
            let wrapped := OwnedItem(Item(v: 1))
            consume(wrapped)
        }
        """
        await assertCompileError(singlePtrTakeRequired, strictness: .easy) { err in
            XCTAssertTrue(err.description.contains("take"), "got: \(err.description)")
        }
    }

    func testSideEffectDocumentationAndRedundancyMatrix() async throws {
        // 1. Easy mode emits 0 warnings for unannotated fns/objects, @sideEffects(Outside), duplicates, and subsumed entries
        let easySilentSrc = """
        fn unannotatedPrint() { println("ok") }
        @sideEffects(Outside) fn explicitOutside() -> Int = 1
        @sideEffects(Time, Time) fn dupTime() -> Int = 2
        @sideEffects(Outside, IO) fn subsumedIO() -> Int = 3
        fn main() {
            unannotatedPrint()
            println(explicitOutside() + dupTime() + subsumedIO())
        }
        """
        let (easyOut, easyWarnings) = try await run(easySilentSrc, strictness: .easy)
        XCTAssertEqual(easyOut, "ok\n6\n")
        XCTAssertTrue(easyWarnings.isEmpty, "unexpected warnings in easy: \(easyWarnings)")

        // 2. Moderate mode: 4 diagnostic templates, canonical formatting, IO.* -> IO collapse, whole-object/whole-union, redundancy
        let modMatrixSrc = """
        @sideEffects(IO.FileSystem) fn fsStub() {}
        @sideEffects(IO.Network) fn netStub() {}
        @sideEffects(Time) fn timeStub() -> Int64 = 1

        // Template 1: specific external effects + IO.* collapse + Time canonical order
        fn doAllIOAndTime() -> Int64 {
            println("x")
            fsStub()
            netStub()
            return timeStub()
        }

        // Template 2: uses Outside (calls unannotated helper + explicit Outside)
        fn unannotatedLeaf() {}
        fn callsUnannotated() {
            unannotatedLeaf()
        }

        // Template 3: no external effects (non-pure: mut param)
        fn bumpLocal(x: mut Array<Int>) {
            x.add(1)
        }

        // Template 4: satisfies full @sideEffects(Pure) rules
        fn computeSquare(x: Int) -> Int {
            return x * x
        }

        // Explicit @sideEffects(Outside) silences missing-annotation warning in moderate
        @sideEffects(Outside)
        fn silencedOutside() -> Int {
            return 9
        }

        // Whole-object and whole-union single warning
        object MultiMethodBox {
            public let a: Int
            public fn getA() -> Int = self.a
            public fn show() { println(self.a) }
        }
        union MultiMethodChoice =
            | One
            | Two {
            public fn tag() -> Int {
                match self {
                    One => return 1
                    Two => return 2
                }
            }
            public fn show() { println("choice") }
        }

        // Exemptions in moderate: where helpers, = expr single-expr fn, methods of annotated object/union, field-only object, variant-only union, synchronized object, fn main()
        struct Plain { x: Int }
        object FieldOnly { public let x: Int }
        union VariantOnly = | A | B
        @sideEffects(IO.Console, Blocking)
        object AnnotatedObj {
            public fn m1() { println("m1") }
            public fn m2() { println("m2") }
        }
        synchronized object SyncOk {
            isolated var v: Int := 0
            public fn get() -> Int = self.v
        }
        fn singleExprExempt(x: Int) -> Int = x + 1
        @sideEffects(Pure) fn withWhere(x: Int) -> Int {
            return innerAdd(x)
        } where {
            fn innerAdd(n: Int) -> Int = n + 1
        }

        // Redundancy warnings vs clean sibling lists
        @sideEffects(Time, Time) fn dupTimeFn() {}
        @sideEffects(Outside, IO) fn subOutsideFn() {}
        @sideEffects(IO, IO.Console) fn subIOFn() {}
        @sideEffects(Globals, Globals.Read) fn subGlobalsFn() {}
        @sideEffects(Globals.Read, Globals.Write) fn cleanGlobalsSiblings() {}
        @sideEffects(IO.Console, IO.FileSystem, IO.Network) fn cleanIOSiblings() {}

        fn main() {
            var arr := [1]
            bumpLocal(mut arr)
            let box := MultiMethodBox(a: 2)
            box.show()
            let ch := MultiMethodChoice.One
            ch.show()
            let ao := AnnotatedObj()
            ao.m1()
            ao.m2()
            let s := SyncOk()
            println(doAllIOAndTime())
            callsUnannotated()
            println(computeSquare(3) + silencedOutside() + singleExprExempt(1) + withWhere(2) + s.get() + ch.tag() + box.getA())
            dupTimeFn()
            subOutsideFn()
            subIOFn()
            subGlobalsFn()
            cleanGlobalsSiblings()
            cleanIOSiblings()
        }
        """
        let (_, modWarnings) = try await run(modMatrixSrc, strictness: .moderate)
        let modMsgs = modWarnings.map(\.description)
        XCTAssertTrue(modMsgs.contains { $0.contains("'doAllIOAndTime'") && $0.contains("@sideEffects(IO, Time)") && $0.contains("@sideEffects(Outside)") }, "msgs: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("'callsUnannotated'") && $0.contains("body uses Outside, Concurrency, Blocking") && $0.contains("add '@sideEffects(Outside, Concurrency, Blocking)'") }, "msgs: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("'bumpLocal'") && $0.contains("body uses no ambient effects") && $0.contains("add '@sideEffects(Contained)'") }, "msgs: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("'computeSquare'") && $0.contains("satisfies purity requirements") && $0.contains("@sideEffects(Pure)") && $0.contains("@sideEffects(Contained)") }, "msgs: \(modMsgs)")
        XCTAssertFalse(modMsgs.contains { $0.contains("'silencedOutside'") }, "unexpected warning for explicit Outside: \(modMsgs)")
        XCTAssertEqual(modMsgs.filter { $0.contains("MultiMethodBox") }.count, 1, "expected 1 whole-object warning: \(modMsgs)")
        XCTAssertEqual(modMsgs.filter { $0.contains("MultiMethodChoice") }.count, 1, "expected 1 whole-union warning: \(modMsgs)")
        XCTAssertFalse(modMsgs.contains { $0.contains("'AnnotatedObj'") || $0.contains("'m1'") || $0.contains("'m2'") || $0.contains("'FieldOnly'") || $0.contains("'VariantOnly'") || $0.contains("'SyncOk'") || $0.contains("'singleExprExempt'") || $0.contains("'innerAdd'") || $0.contains("'main'") }, "exempt items warned: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("duplicate side effect 'Time'") }, "msgs: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("'IO'") && $0.contains("'Outside'") }, "msgs: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("'IO.Console'") && $0.contains("'IO'") }, "msgs: \(modMsgs)")
        XCTAssertTrue(modMsgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("'Globals.Read'") && $0.contains("'Globals'") }, "msgs: \(modMsgs)")
        XCTAssertFalse(modMsgs.contains { $0.contains("'cleanGlobalsSiblings'") || $0.contains("'cleanIOSiblings'") || $0.contains("Globals.Write") }, "sibling lists warned: \(modMsgs)")

        // 3. Laborious mode: unannotated = expr and unannotated object error; broad @sideEffects(Outside) warns; IO/Globals do not
        await assertCompileError("""
        fn sq(x: Int) -> Int = x * x
        fn main() {}
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[missingSideEffects]") && err.description.contains("@sideEffects(Pure)"), "got: \(err.description)")
        }
        await assertCompileError("""
        object UnannotatedObj {
            public let x: Int
            public fn get() -> Int = self.x
        }
        fn main() {}
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[missingSideEffects]") && err.description.contains("UnannotatedObj"), "got: \(err.description)")
        }

        let labBroadSrc = """
        @sideEffects(IO.Network) fn netStub() {}
        @sideEffects(Time) fn timeStub() -> Int64 = 1
        var g: Int := 0

        @sideEffects(Outside)
        fn syncUser() -> Int64 {
            netStub()
            return timeStub()
        }

        @sideEffects(Outside)
        fn mutateArr(xs: mut Array<Int>) {
            xs.add(1)
        }

        @sideEffects(Outside)
        fn formatNum(x: Int) -> Int = x + 1

        // Broad @sideEffects(IO) and @sideEffects(Globals) do NOT emit broad-umbrella warnings
        @sideEffects(IO, Blocking)
        fn ioWrapper() { println("wrap") }
        @sideEffects(Globals)
        fn globalsWrapper() -> Int {
            g := g + 1
            return g
        }

        // Redundancy still emits warning (not error) in laborious, and exemptions remain clean
        @sideEffects(Time, Time)
        fn dupWarn() {}

        @sideEffects(IO.Console, Blocking)
        object CleanObj {
            public fn speak() { println("hi") }
        }
        synchronized object CleanSync {
            isolated var v: Int := 0
            public fn get() -> Int = self.v
        }
        @sideEffects(Pure)
        fn useWhere(x: Int) -> Int {
            return helper(x)
        } where {
            fn helper(n: Int) -> Int = n
        }

        fn main() {
            var a := [1]
            mutateArr(mut a)
            let c := CleanObj()
            c.speak()
            let s := CleanSync()
            ioWrapper()
            dupWarn()
            println(syncUser() + Int64(formatNum(1) + globalsWrapper() + useWhere(2) + s.get()))
        }
        """
        let (_, labWarnings) = try await run(labBroadSrc, strictness: .laborious)
        let labMsgs = labWarnings.map(\.description)
        XCTAssertTrue(labMsgs.contains { $0.contains("[broadSideEffects]") && $0.contains("'syncUser'") && $0.contains("narrow to '@sideEffects(IO.Network, Time)'") }, "msgs: \(labMsgs)")
        XCTAssertTrue(labMsgs.contains { $0.contains("[broadSideEffects]") && $0.contains("'mutateArr'") && $0.contains("narrow to '@sideEffects(Contained)'") }, "msgs: \(labMsgs)")
        XCTAssertTrue(labMsgs.contains { $0.contains("[broadSideEffects]") && $0.contains("'formatNum'") && $0.contains("replace with '@sideEffects(Pure)'") }, "msgs: \(labMsgs)")
        XCTAssertTrue(labMsgs.contains { $0.contains("[redundantSideEffects]") && $0.contains("duplicate side effect 'Time'") }, "msgs: \(labMsgs)")
        XCTAssertFalse(labMsgs.contains { $0.contains("'ioWrapper'") || $0.contains("'globalsWrapper'") }, "IO/Globals should not warn broad: \(labMsgs)")
    }


    // MARK: - 11. Speculative Type-Checker Rollback

    func testGenericNewtypeConversionProbeRollsBackStrictnessState() throws {
        let source = """
        newtype Id = Int
        struct Box<T> { value: T }
        @sideEffects(Pure) fn takeInt(v: Int) -> Int { return v }
        fn main() {
            let id: Id := Id(7)
            let b := Box<Int>(takeInt(id))
            println(b.value)
        }
        """
        let warnings = try check(source, strictness: .moderate)
        let implicit = warnings.filter { $0.description.contains("[implicitNewtypeConversion]") }
        XCTAssertEqual(implicit.count, 1, "unexpected warnings: \(warnings)")
        XCTAssertTrue(implicit[0].description.contains("from 'Id' to 'Int64'"), "got: \(implicit[0].description)")
    }

    func testSpeculativeEqualityRetryRollsBackCheckerState() throws {
        let takeSource = """
        struct Data { v: Int }
        @sideEffects(Contained) fn consume<T>(take x: single mut ptr Data) -> T {
            while true {}
        }
        fn main() {
            let p: single mut ptr Data := Data(v: 1)
            let rhs: Int := 5
            let eq := (consume(take p) == rhs)
            println(eq)
        }
        """
        _ = try check(takeSource)

        let warningSource = """
        newtype Id = Int
        @sideEffects(Pure) fn takeInt(v: Int) -> Int { return v }
        @sideEffects(Pure) fn choose<T>(x: Int) -> T {
            while true {}
        }
        fn main() {
            let id: Id := Id(7)
            let rhs: Int := 5
            let eq := (choose(takeInt(id)) == rhs)
            println(eq)
        }
        """
        let warnings = try check(warningSource, strictness: .moderate)
        let implicit = warnings.filter { $0.description.contains("[implicitNewtypeConversion]") }
        XCTAssertEqual(implicit.count, 1, "unexpected warnings: \(warnings)")
    }

    func testSpeculativeInferenceRetryRollsBackCheckerState() throws {
        let takeSource = """
        struct Data { v: Int }
        struct Box<T> { value: T }
        @sideEffects(Contained) fn make<U>(take x: single mut ptr Data) -> Box<U> {
            while true {}
        }
        @sideEffects(Pure) fn combine<T>(a: Box<T>, b: Box<T>) -> T {
            return b.value
        }
        fn main() {
            let p: single mut ptr Data := Data(v: 1)
            let b: Box<Int> := Box(5)
            let x := combine(make(take p), b)
            println(x)
        }
        """
        _ = try check(takeSource)

        let warningSource = """
        newtype Id = Int
        @sideEffects(Pure) fn takeInt(v: Int) -> Int { return v }
        @sideEffects(Pure) fn make<T>(x: Int) -> T {
            while true {}
        }
        struct Box<T> { value: T }
        @sideEffects(Pure) fn combine<T>(a: T, b: Box<T>) -> T { return a }
        fn main() {
            let id: Id := Id(7)
            let b: Box<Int> := Box(5)
            let x := combine(make(takeInt(id)), b)
            println(x)
        }
        """
        let warnings = try check(warningSource, strictness: .moderate)
        let implicit = warnings.filter { $0.description.contains("[implicitNewtypeConversion]") }
        XCTAssertEqual(implicit.count, 1, "unexpected warnings: \(warnings)")
    }

    func testEffectAgnosticGenericsSuppressBroadSideEffects() throws {
        let src = """
        typespec Measurable = object {
            fn measure() -> Int
        }

        @sideEffects(Outside)
        fn measureTwice<T: Measurable>(x: T) -> Int {
            return x.measure() + x.measure()
        }

        @sideEffects(Outside)
        object Wrapper<T: Measurable> {
            public let item: T
            public fn total() -> Int {
                return self.item.measure()
            }
        }

        @sideEffects(Pure)
        object Fixed implements Measurable {
            public fn measure() -> Int { return 5 }
        }

        fn main() {
            let w := Wrapper<Fixed>(item: Fixed())
            println(measureTwice(Fixed()) + w.total())
        }
        """
        let warnings = try check(src, strictness: .laborious)
        let broad = warnings.filter { $0.description.contains("[broadSideEffects]") }
        XCTAssertTrue(broad.isEmpty, "unexpected [broadSideEffects] warnings: \(broad)")
    }

    func testForbidSideEffectsStrictnessHeadersMainAndRedundancy() throws {
        // 1. Header @forbidSideEffects satisfies [missingSideEffects] and emits no [broadSideEffects]
        //    on either the header or fn main() under laborious.
        let headerAndMain = """
        @forbidSideEffects(Globals)
        object Service {
            public fn value() -> Int { return 42 }
        }
        @forbidSideEffects(Globals)
        fn main() {
            let s := Service()
            println(s.value())
        }
        """
        let headerWarnings = try check(headerAndMain, strictness: .laborious)
        XCTAssertTrue(headerWarnings.isEmpty, "unexpected warnings: \(headerWarnings)")

        // 2. Full-universe subtraction is valid in all levels; silent in easy; warns in moderate/laborious.
        let fullUniverse = """
        @forbidSideEffects(Outside, Concurrency, Blocking, Globals)
        fn main() {}
        """
        XCTAssertTrue(try check(fullUniverse, strictness: .easy).isEmpty)
        for level in [LilaStrictnessLevel.moderate, .laborious] {
            let warnings = try check(fullUniverse, strictness: level)
            XCTAssertTrue(
                warnings.contains { $0.description.contains("[redundantSideEffects]") && $0.description.contains("@sideEffects(Contained)") },
                "expected full-universe [redundantSideEffects] warning in \(level), got: \(warnings)"
            )
        }

        // 3. Duplicate and subsumed entries emit [redundantSideEffects] in moderate/laborious (silent in easy).
        let redundant = """
        typespec Spec = object {
            @forbidSideEffects(Time, Time)
            fn a() -> Int
        }
        @forbidSideEffects(Outside, IO)
        object SubObj {
            public fn b() -> Int { return 1 }
        }
        @forbidSideEffects(Globals, Globals.Read)
        fn main() {}
        """
        XCTAssertTrue(try check(redundant, strictness: .easy).isEmpty)
        for level in [LilaStrictnessLevel.moderate, .laborious] {
            let warnings = try check(redundant, strictness: level)
            let red = warnings.filter { $0.description.contains("[redundantSideEffects]") }
            XCTAssertGreaterThanOrEqual(red.count, 3, "expected >=3 redundant warnings in \(level), got: \(warnings)")
        }
    }
}
