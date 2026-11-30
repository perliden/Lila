import XCTest
@testable import LilaCompiler

final class LilaStrictnessTests: XCTestCase {
    private func run(
        _ source: String,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaInterpreter.runAndCaptureOutputWithWarnings(source: source, strictness: strictness)
    }

    private func runFiles(
        _ files: [LilaSourceFile],
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaInterpreter.runAndCaptureOutputWithWarnings(files: files, strictness: strictness)
    }

    private func check(
        _ source: String,
        strictness: LilaStrictnessLevel = .beginner
    ) throws -> [LilaCompileWarning] {
        try LilaInterpreter.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            strictness: strictness
        )
    }

    private func checkFiles(
        _ files: [LilaSourceFile],
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .beginner
    ) throws -> [LilaCompileWarning] {
        try LilaInterpreter.checkOnlyWithWarnings(
            files: files,
            stdlibPath: stdlibPath,
            strictness: strictness
        )
    }

    private func assertCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .beginner,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void = { _ in }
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
        strictness: LilaStrictnessLevel = .beginner,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void = { _ in }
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
        @sideEffects(IO.Console)
        func main() {
            let x := 10
            var y := 20
            y := 30
            for i in 0..2 {
                let _ignored := 1
            }
            println("ok")
        }
        """

        // Beginner: warnings for x, y, i (not _ignored)
        let (_, begWarnings) = try await run(unusedSrc, strictness: .beginner)
        XCTAssertTrue(begWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'x'") })
        XCTAssertTrue(begWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'y'") })
        XCTAssertTrue(begWarnings.contains { $0.description.contains("[unusedLocal]") && $0.description.contains("'i'") })
        XCTAssertFalse(begWarnings.contains { $0.description.contains("_ignored") })

        // Strict: warnings for unusedLocal (not redundant unnecessaryMutability on unread y)
        let (_, strictWarnings) = try await run(unusedSrc, strictness: .strict)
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

        @sideEffects(IO.Console)
        func main() {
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
        func main() {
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
        func work() -> Result<Int, String> {
            return Ok(1)
        }

        func main() {
            work()
        }
        """
        let (_, begWarnings) = try await run(src, strictness: .beginner)
        XCTAssertEqual(begWarnings.count, 1)
        XCTAssertTrue(begWarnings[0].description.contains("[discardedResult]"))

        let (_, strictWarnings) = try await run(src, strictness: .strict)
        XCTAssertEqual(strictWarnings.count, 1)
        XCTAssertTrue(strictWarnings[0].description.contains("[discardedResult]"))

        await assertCompileError(src, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[discardedResult]"), "got: \(err.description)")
        }

        // `let _ := work()` silences discardedResult in beginner and strict; `try` does not warn
        let silencedSrc = """
        func work() -> Result<Void, String> {
            return Ok
        }
        func caller() -> Result<Void, String> {
            try work()
            let _ := work()
            return Ok
        }
        func main() {
            let _ := caller()
        }
        """
        let (_, bw) = try await run(silencedSrc, strictness: .beginner)
        XCTAssertTrue(bw.isEmpty, "unexpected warnings: \(bw)")
        let (_, sw) = try await run(silencedSrc, strictness: .strict)
        XCTAssertTrue(sw.isEmpty, "unexpected warnings: \(sw)")
    }

    // MARK: - 3. Rule 3: unusedParameter

    func testUnusedParameterMatrixAndExemptions() async throws {
        let src = """
        @sideEffects(IO.Console)
        func greet(name: String, extra: Int) {
            println(name)
        }

        @sideEffects(IO.Console)
        func main() {
            greet("Lila", 42)
        }
        """
        let (_, bw) = try await run(src, strictness: .beginner)
        XCTAssertFalse(bw.contains { $0.description.contains("[unusedParameter]") })

        let (_, sw) = try await run(src, strictness: .strict)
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
            func greet(who: String, context: Int)
        }

        /// Concrete greeter.
        public object ConsoleGreeter implements Greeter {
            let prefix: String
            /// Init with prefix.
            public func init(prefix: String, _unusedTag: Int) {
                self.prefix := prefix
            }
            /// Greet a person.
            public func greet(who: String, _context: Int) {
                let _ := self.prefix
                helper(who, 0)
            }
            where
                func helper(w: String, _unusedInWhere: Int) {
                    let _keep := w
                }
        }
        """
        let warnings = try checkFiles([LilaSourceFile(name: "api.lila", source: exemptSrc)])
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")

        // Unused parameter inside where helper must fail in laborious
        let badWhereParamSrc = """
        @strictness(laborious)
        func f(x: Int) -> Int = h(x, 1)
        where
            func h(a: Int, unusedB: Int) -> Int = a
        func main() {}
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
        public func dbl(x: Int) -> Int = x * 2
        /// Triple value.
        public func trp(x: Int) -> Int = x * 3
        """

        let wholeUnusedEntry = """
        open mathlib
        func main() {}
        """
        XCTAssertFalse(try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: wholeUnusedEntry),
        ], strictness: .beginner).contains { $0.description.contains("[unusedOpen]") })

        let wholeStrict = try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: wholeUnusedEntry),
        ], strictness: .strict)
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
        @sideEffects(IO.Console)
        func main() {
            println(dbl(3))
        }
        """
        let selWarnings = try checkFiles([
            LilaSourceFile(name: "mathlib.lila", source: modSrc),
            LilaSourceFile(name: "main.lila", source: selectiveSrc),
        ], strictness: .strict)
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
        @sideEffects(IO.Console, State)
        func main() {
            var localX := 5
            println(localX + globalCounter)
        }
        """
        let (_, bw) = try await run(unmutatedVarSrc, strictness: .beginner)
        XCTAssertFalse(bw.contains { $0.description.contains("[unnecessaryMutability]") })

        let (_, sw) = try await run(unmutatedVarSrc, strictness: .strict)
        XCTAssertTrue(sw.contains { $0.description.contains("[unnecessaryMutability]") && $0.description.contains("'localX'") })
        XCTAssertTrue(sw.contains { $0.description.contains("[unnecessaryMutability]") && $0.description.contains("'globalCounter'") })

        await assertCompileError(unmutatedVarSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unnecessaryMutability]"))
        }

        // Valid mutations (reassignment, struct field mutation, mutating method, mut local borrow)
        let validMutSrc = """
        @strictness(laborious)
        struct Point { x: Int }
        object Box {
            var v: Int
            public func init(v: Int) { self.v := v }
            public mutating func bump() {
                self.v := self.v + 1
            }
            public func value() -> Int = self.v
        }
        func addOne(p: local mut ptr Point) {
            p.x := p.x + 1
        }
        @sideEffects(IO.Console)
        func main() {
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

        // mutating func not mutating self -> error in laborious
        let nonMutatingMethodSrc = """
        object Reader {
            let n: Int
            public func init(n: Int) { self.n := n }
            public mutating func peek() -> Int {
                return self.n
            }
        }
        func main() {}
        """
        await assertCompileError(nonMutatingMethodSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unnecessaryMutability]") && err.description.contains("peek"))
        }

        // Typespec requiring mutating func exempts empty/non-mutating implementation
        let typespecExemptSrc = """
        @strictness(laborious)
        typespec Resettable = object {
            mutating func reset()
        }
        object NoopCounter implements Resettable {
            public let id: Int
            public func init(id: Int) { self.id := id }
            public mutating func reset() {
            }
        }
        func main() {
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
        public func helper() -> Int = 1
        public object Box {
            public var count: Int
            public func init(count: Int) { self.count := count }
            public func get() -> Int = self.count
        }
        """
        XCTAssertTrue(try checkFiles([LilaSourceFile(name: "docs_test.lila", source: missingSrc)], strictness: .beginner).isEmpty)

        let strictWarnings = try checkFiles([LilaSourceFile(name: "docs_test.lila", source: missingSrc)], strictness: .strict)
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
        @pure
        public func add(a: Int, b: Int) -> Int = helper(a, b)
        where
            func helper(x: Int, y: Int) -> Int = x + y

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
            func name() -> String
        }

        /** Public object documenting public members only. */
        public object Account {
            /// Current balance.
            public var balance: Int
            private let secret: Int

            /// Creates an account.
            public func init(balance: Int) {
                self.balance := balance
                self.secret := 1
            }

            deinit {}

            /// Reads balance.
            public func read() -> Int = self.balance + helper(self.secret)
            where
                func helper(s: Int) -> Int = s

            private func hidden() -> Int = self.secret
        }

        /// Public inline submodule.
        public module sub {
            /// Exported constant.
            public let VAL := 10
        }

        private func privateHelper() -> Int = 0
        """
        let goodWarnings = try checkFiles([LilaSourceFile(name: "good_docs.lila", source: goodSrc)])
        XCTAssertTrue(goodWarnings.isEmpty, "unexpected warnings: \(goodWarnings)")
    }

    // MARK: - 7. Rules 7 & 8: tryForbidden & unexaminedResult

    func testTryForbiddenAndUnexaminedResultInLaborious() async throws {
        // `try` allowed in beginner/strict, forbidden in laborious
        let trySrc = """
        func inner() -> Result<Int, String> = Ok(10)
        func outer() -> Result<Int, String> {
            let x := try inner()
            return Ok(x + 1)
        }
        func main() {
            let _ := outer()
        }
        """
        _ = try await run(trySrc, strictness: .beginner)
        _ = try await run(trySrc, strictness: .strict)
        await assertCompileError(trySrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[tryForbidden]"), "got: \(err.description)")
        }

        // Catch-all wildcard `_ =>` rejected in laborious (allowed in strict)
        let wildcardMatchSrc = """
        func f() -> Result<Int, String> = Ok(1)
        @sideEffects(IO.Console)
        func main() {
            match f() {
                _ => { println("ignored") }
            }
        }
        """
        _ = try await run(wildcardMatchSrc, strictness: .strict)
        await assertCompileError(wildcardMatchSrc, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        // `let _ := f()` and `let _r := f()` rejected in laborious
        await assertCompileError("""
        func f() -> Result<Int, String> = Ok(1)
        func main() {
            let _ := f()
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        func f() -> Result<Int, String> = Ok(1)
        func main() {
            let _r := f()
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        // Local Result variable unconsumed at scope exit, overwritten, or skipped on one branch / early return
        await assertCompileError("""
        func f() -> Result<Int, String> = Ok(1)
        func main() {
            let r := f()
        }
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        func f() -> Result<Int, String> = Ok(1)
        func main() {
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
        func f() -> Result<Int, String> = Ok(1)
        func testCond(flag: Bool) {
            let r := f()
            if flag {
                match r {
                    Ok(_) => {}
                    Err(_) => {}
                }
            }
        }
        func main() {}
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        await assertCompileError("""
        func f() -> Result<Int, String> = Ok(1)
        func testEarly(flag: Bool) -> Int {
            let r := f()
            if flag {
                return 0
            }
            match r {
                Ok(v) => { return v }
                Err(_) => { return -1 }
            }
        }
        func main() {}
        """, strictness: .laborious) { err in
            XCTAssertTrue(err.description.contains("[unexaminedResult]"), "got: \(err.description)")
        }

        // Accepted Result patterns in laborious: explicit Ok/Err, Ok(_)/Err(_), direct forwarding, helper transfer, all-branch examination
        let validLaboriousSrc = """
        @strictness(laborious)
        func produce(ok: Bool) -> Result<Int, String> {
            if ok {
                return Ok(21)
            }
            return Err("nope")
        }
        func forward(ok: Bool) -> Result<Int, String> = produce(ok)
        func unwrapOr(r: Result<Int, String>, fallback: Int) -> Int {
            match r {
                Ok(v) => { return v }
                Err(_) => { return fallback }
            }
        }
        func checkBothPaths(flag: Bool) -> Int {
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
        @sideEffects(IO.Console)
        func main() {
            match forward(true) {
                Ok(v) => { println(v) }
                Err(_) => { println(0) }
            }
            println(checkBothPaths(false))
        }
        """
        let (out, warnings) = try await run(validLaboriousSrc)
        XCTAssertEqual(out, "21\n-1\n")
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")
    }

    // MARK: - 8. Scoping, Precedence, Multi-file, std, Syntax Errors & Identifier Compatibility

    func testScopingPrecedenceAndGradualAdoption() async throws {
        // File-level `@strictness(laborious)` overrides CLI `--strictness=beginner`,
        // while inline `@strictness(beginner) module` overrides outer `laborious` AND vice versa.
        let libFile = LilaSourceFile(name: "lib.lila", source: """
        @strictness(laborious)
        /// Core math module.
        module core

        /// Adds two numbers.
        public func add(a: Int, b: Int) -> Int = a + b

        /// Legacy helper submodule allowed to opt down.
        @strictness(beginner)
        public module legacy {
            public func oldHelper(unusedParam: Int) -> Int = 5
        }
        """)

        let entryFile = LilaSourceFile(name: "main.lila", source: """
        open core
        open core.legacy

        @sideEffects(IO.Console)
        func main() {
            let x := add(2, 3)
            let y := oldHelper(9)
            println(x + y)
        }
        """)

        let (out, warnings) = try await runFiles([libFile, entryFile], strictness: .beginner)
        XCTAssertEqual(out, "10\n")
        XCTAssertTrue(warnings.isEmpty, "unexpected warnings: \(warnings)")

        // Multi-file logical module: sibling files in same module keep independent file-level strictness
        let partA = LilaSourceFile(name: "part_a.lila", source: """
        @strictness(laborious)
        module split_mod

        /// Documented function A.
        public func fnA() -> Int = 4
        """)
        let partB = LilaSourceFile(name: "part_b.lila", source: """
        @strictness(beginner)
        module split_mod

        public func fnB(unused: Int) -> Int = 6
        """)
        let splitMain = LilaSourceFile(name: "main.lila", source: """
        open split_mod
        @sideEffects(IO.Console)
        func main() {
            println(fnA() + fnB(0))
        }
        """)
        let (splitOut, splitWarnings) = try await runFiles([partA, partB, splitMain], strictness: .beginner)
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
        public func stdHelper(unusedStdParam: Int) -> Int = 11
        """
        try stdSource.write(to: stdPath, atomically: true, encoding: .utf8)

        let stdFile = LilaSourceFile(name: "prelude.lila", source: stdSource, filePath: stdPath.path)
        let userFile = LilaSourceFile(
            name: "main.lila",
            source: """
            @sideEffects(IO.Console)
            func main() {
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
        // Parse errors on invalid strictness level or bad placement
        for badSource in [
            "@strictness(rigorous)\nfunc main() {}",
            "@strictness()\nfunc main() {}",
            "module foo\n@strictness(laborious)\nfunc main() {}",
            "let x := 1\n@strictness(laborious)\nfunc main() {}",
            "@strictness(strict)\n@strictness(laborious)\nmodule m",
            "@strictness(strict) func f() {}\nfunc main() {}",
            "func f() {\n    @strictness(strict)\n    let x := 1\n}\nfunc main() {}",
        ] {
            XCTAssertThrowsError(try parseLila(source: badSource), "expected parse error for:\n\(badSource)")
        }

        // `strictness` remains valid as an ordinary variable, function, and module name
        let identSrc = """
        module strictness
        public func getStrictness(strictness: Int) -> Int = strictness + 1
        """
        let mainSrc = """
        open strictness
        @sideEffects(IO.Console)
        func main() {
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
        let env = LilaEnvironment()
        let warnings = Collector()
        let repl = LilaInterpreter(backend: .vm, strictness: .beginner, warningHandler: { w in
            warnings.items.append(w)
        })

        // Beginner turn: unused parameter allowed
        _ = try await repl.runInteractive(source: "func f(unused: Int) -> Int = 1", environment: env, strictness: .beginner)
        XCTAssertFalse(warnings.items.contains { $0.description.contains("[unusedParameter]") })

        // Switch to strict: unused parameter warns
        _ = try await repl.runInteractive(source: "func g(unused: Int) -> Int = 2", environment: env, strictness: .strict)
        XCTAssertTrue(warnings.items.contains { $0.description.contains("[unusedParameter]") && $0.description.contains("'unused'") })

        // Top-level @strictness rejected in REPL
        do {
            _ = try await repl.runInteractive(source: "@strictness(laborious)", environment: env, strictness: .beginner)
            XCTFail("Expected top-level @strictness directive to fail in REPL")
        } catch let err as LilaCompileError {
            XCTAssertTrue(err.description.contains("@strictness"), "got: \(err)")
        }

        // Inline `@strictness(...) module` works in REPL
        do {
            _ = try await repl.runInteractive(source: """
            @strictness(laborious)
            module repl_strict {
                public func bad(u: Int) -> Int = 1
            }
            """, environment: env, strictness: .beginner)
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
        func checkUnusedParam(p: Int) -> Int = 7
        func main() {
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

        // `--strictness=strict`: exits 0 and prints warning to stderr
        let strictRes = try runCLI(["check", "--strictness=strict", srcFile.path])
        XCTAssertEqual(strictRes.status, 0, "stderr: \(strictRes.stderr)")
        XCTAssertTrue(strictRes.stderr.contains("Warning: [unusedParameter]"), "stderr: \(strictRes.stderr)")

        // `--strictness=laborious`: exits non-zero with compile error
        let labRes = try runCLI(["check", "--strictness=laborious", srcFile.path])
        XCTAssertNotEqual(labRes.status, 0)
        XCTAssertTrue(labRes.stderr.contains("[unusedParameter]"), "stderr: \(labRes.stderr)")

        // Invalid `--strictness=bogus`: exits non-zero
        let badFlagRes = try runCLI(["check", "--strictness=bogus", srcFile.path])
        XCTAssertNotEqual(badFlagRes.status, 0)
        XCTAssertTrue(badFlagRes.stderr.contains("unknown strictness level"))

        // REPL `:strictness` and `:strictness laborious`
        let replRes = try runCLI([], stdin: ":strictness\n:strictness laborious\nfunc u(a: Int) -> Int = 1\nexit\n")
        XCTAssertTrue(replRes.stdout.contains("Strictness: beginner"), "stdout: \(replRes.stdout)")
        XCTAssertTrue(replRes.stdout.contains("Strictness set to laborious"), "stdout: \(replRes.stdout)")
        XCTAssertTrue(replRes.stderr.contains("[unusedParameter]"), "stderr: \(replRes.stderr)")
    }
}
