import XCTest
@testable import LilaCompiler

final class LilaModuleTests: XCTestCase {
    private func runFiles(_ files: [(String, String)]) async throws -> String {
        let sources = files.map { LilaSourceFile(name: $0.0, source: $0.1) }
        return try await LilaInterpreter.runAndCaptureOutput(files: sources)
    }

    private func assertCompileError(
        _ files: [(String, String)],
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(try await runFiles(files), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    // MARK: - 1. Multi-File Compilation, Entry File & Top-Level Uniqueness

    func testMultiFileCompilationAndArgumentOrderIndependence() async throws {
        let entry = ("entry.lila", """
        open Math.Statistics

        func main() {
            println(calculateMean(10, 20))
            println(Math.Geometry.square(5))
        }
        """)
        let stats = ("stats.lila", """
        // Leading comment before file-level module header
        module Math

        public module Statistics {
            public func calculateMean(a: Int, b: Int) -> Int {
                return (a + b) / 2
            }
        }

        public module Geometry {
            public func square(x: Int) -> Int {
                return x * x
            }
        }
        """)

        try await assertEqualAsync(try await runFiles([entry, stats]), "15\n25\n")
        try await assertEqualAsync(try await runFiles([stats, entry]), "15\n25\n")
    }

    func testExplicitPublicFileHeaderAndEntryFileRules() async throws {
        let lib = ("lib.lila", """
        public module Alpha.Beta

        public func value() -> Int = 42
        """)
        let app = ("app.lila", """
        func main() {
            println(Alpha.Beta.value())
        }
        """)
        try await assertEqualAsync(try await runFiles([lib, app]), "42\n")

        // Private file-level module header rejected
        await assertCompileError([
            ("bad.lila", "private module Secret\npublic func x() -> Int = 1"),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .privateFileLevelModule("Secret"))
        }

        // Multiple entry files rejected
        await assertCompileError([
            ("a.lila", "func helper() -> Int = 1"),
            ("b.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .multipleEntryFiles(["a.lila", "b.lila"]))
        }

        // No entry file rejected on `run`
        await assertCompileError([
            ("lib.lila", "module Lib\npublic func f() -> Int = 1"),
        ]) { err in
            XCTAssertEqual(err, .noEntryFile)
        }

        // Check-only over library modules without entry file succeeds
        try LilaInterpreter.checkOnly(files: [
            LilaSourceFile(name: "lib1.lila", source: "module LibA\npublic func a() -> Int = 1"),
            LilaSourceFile(name: "lib2.lila", source: "module LibB\npublic func b() -> Int = LibA.a() + 1"),
        ])

        // Entry file missing `main`
        await assertCompileError([
            ("main.lila", "func notMain() -> Int = 1"),
        ]) { err in
            XCTAssertEqual(err, .missingEntryPoint("main"))
        }

        // `main` cannot be an alias, constant, type, or imported via `open`
        await assertCompileError([
            ("main.lila", "func start() {}\nalias main = start"),
        ]) { err in
            guard case .invalidEntryPoint = err else {
                XCTFail("expected invalidEntryPoint, got \(err)")
                return
            }
        }
        await assertCompileError([
            ("main.lila", "let main := 42"),
        ]) { err in
            guard case .invalidEntryPoint = err else {
                XCTFail("expected invalidEntryPoint, got \(err)")
                return
            }
        }
        await assertCompileError([
            ("mod.lila", "module Mod\npublic func main() {}"),
            ("main.lila", "open Mod"),
        ]) { err in
            XCTAssertEqual(err, .missingEntryPoint("main"))
        }
    }

    func testTopLevelModuleUniquenessAcrossFiles() async throws {
        await assertCompileError([
            ("stats.lila", "module Math.Statistics\npublic func a() -> Int = 1"),
            ("prob.lila", "module Math.Probability\npublic func b() -> Int = 2"),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .duplicateTopLevelModule("Math"))
        }
    }

    // MARK: - 2. Parse Rules, Nested Modules & Dotted Paths

    func testBracelessHeaderPlacementAndSameLineBraceParseErrors() throws {
        XCTAssertThrowsError(try parseLila(source: "module A\n{\n func f() {} \n}")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        XCTAssertThrowsError(try parseLila(source: "func f() {}\nmodule A")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        XCTAssertThrowsError(try parseLila(source: "module Outer {\n module Inner\n func f() {} \n}")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        XCTAssertThrowsError(try parseLila(source: "func f() {\n module Inner\n}")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
    }

    func testNestedModulesDottedPathsAndStructuralErrors() async throws {
        // Dotted nested module `public module A.B { ... }` makes both A and B public
        let nestedPublic = """
        module Outer {
            public module A.B {
                public func val() -> Int = 99
            }
            public func call() -> Int = A.B.val()
        }
        func main() {
            println(Outer.call())
            println(Outer.A.B.val())
        }
        """
        try await assertEqualAsync(try await runFiles([("main.lila", nestedPublic)]), "99\n99\n")

        // Dotted nested module `module A.B { ... }` without `public` makes BOTH A and B private
        await assertCompileError([
            ("main.lila", """
            module Outer {
                module A.B {
                    public func val() -> Int = 99
                }
                public func call() -> Int = A.B.val()
            }
            func main() {}
            """),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleModule("Outer.A.B"))
        }

        // Accessing `Outer.A.B.val()` from outside fails because `A` is private
        await assertCompileError([
            ("main.lila", """
            module Outer {
                module A.B {
                    public func val() -> Int = 99
                }
            }
            func main() {
                println(Outer.A.B.val())
            }
            """),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleModule("Outer.A"))
        }

        // Duplicate dotted segment in same parent rejected
        await assertCompileError([
            ("main.lila", """
            module Outer {
                module Internal.A { public func f() -> Int = 1 }
                module Internal.B { public func g() -> Int = 2 }
            }
            func main() {}
            """),
        ]) { err in
            XCTAssertEqual(err, .duplicateDeclaration("Internal"))
        }

        // Nested module cannot share name with ancestor or top-level module
        await assertCompileError([
            ("main.lila", """
            module Outer {
                module Outer {
                }
            }
            func main() {}
            """),
        ]) { err in
            guard case .nameShadowsModule = err else {
                XCTFail("expected nameShadowsModule, got \(err)")
                return
            }
        }

        // Module cannot be declared inside a function
        await assertCompileError([
            ("main.lila", """
            func main() {
                module Local { }
            }
            """),
        ]) { err in
            XCTAssertEqual(err, .moduleInsideFunction("Local"))
        }
    }

    // MARK: - 3. Hierarchical Privacy & Object Visibility

    func testHierarchicalPrivacySpecExample() async throws {
        let statsFile = ("statistics.lila", """
        module Statistics

        func internalHelper() -> Int = 7

        module Helpers {
            public func assist() -> Int {
                return internalHelper() + 3
            }
        }

        public module Algorithms {
            open Helpers

            public func calculate() -> Int {
                return internalHelper() + assist()
            }
        }
        """)
        let mainFile = ("main.lila", """
        func main() {
            println(Statistics.Algorithms.calculate())
        }
        """)
        try await assertEqualAsync(try await runFiles([statsFile, mainFile]), "17\n")

        // Outside code cannot access private nested module `Helpers` or `internalHelper`
        await assertCompileError([
            statsFile,
            ("main.lila", "func main() { println(Statistics.Helpers.assist()) }"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleModule("Statistics.Helpers"))
        }

        await assertCompileError([
            statsFile,
            ("main.lila", "func main() { println(Statistics.internalHelper()) }"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleDeclaration("Statistics.internalHelper"))
        }

        // `open` cannot bypass visibility
        await assertCompileError([
            statsFile,
            ("main.lila", "open Statistics\nfunc main() { println(internalHelper()) }"),
        ]) { err in
            XCTAssertEqual(err, .undefinedFunction("internalHelper"))
        }
    }

    func testObjectVisibilityInModulesRemainsTypeScopedForPrivateAndSelfOnlyForIsolated() async throws {
        let objMod = ("vault.lila", """
        module VaultMod

        struct SecretKey { code: Int }

        public object Vault {
            isolated var secret: Int := 10
            private var shared: Int := 20
            private var key: SecretKey := SecretKey(code: 99)
            public let tag: String := "ok"

            public func sumWith(other: Vault) -> Int {
                return self.secret + self.shared + other.shared + self.key.code
            }
        }

        public func readPublic(v: Vault) -> String {
            return v.tag
        }
        """)

        let okMain = ("main.lila", """
        func main() {
            let a := VaultMod.Vault()
            let b := VaultMod.Vault()
            println(a.sumWith(b))
            println(VaultMod.readPublic(a))
        }
        """)
        try await assertEqualAsync(try await runFiles([objMod, okMain]), "149\nok\n")

        // Sibling function in the SAME module cannot access object's `private` field!
        await assertCompileError([
            ("bad.lila", """
            module M
            public object Box {
                private var x: Int := 1
            }
            public func peek(b: Box) -> Int {
                return b.x
            }
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleMember(type: "M.Box", member: "x"))
        }

        // `isolated` field still rejects non-self access even inside the same object
        await assertCompileError([
            ("bad.lila", """
            module M
            public object Box {
                isolated var x: Int := 1
                public func peek(other: Box) -> Int {
                    return other.x
                }
            }
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            guard case .isolationError = err else {
                XCTFail("expected isolationError, got \(err)")
                return
            }
        }
    }

    // MARK: - 3.1 Effective Visibility & 3.3 Reflection

    func testPublicSignatureEffectiveVisibilityRule() async throws {
        // Allowed: `public func` inside `private` nested module `M` using a type `private` to `M`'s parent
        let allowed = """
        module Outer {
            struct ParentPrivate { x: Int }

            module M {
                public func make() -> ParentPrivate {
                    return ParentPrivate(x: 42)
                }
            }

            public func run() -> Int {
                return M.make().x
            }
        }
        func main() {
            println(Outer.run())
        }
        """
        try await assertEqualAsync(try await runFiles([("main.lila", allowed)]), "42\n")

        // Rejected: `public func` in `public` module exposing `private` struct
        await assertCompileError([
            ("m.lila", """
            module M
            struct Hidden { x: Int }
            public func leak() -> Hidden { return Hidden(x: 1) }
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "M.leak", type: "M.Hidden"))
        }

        // Rejected: `public func` inside `private` nested module `M` exposing type `private` to `M` itself
        await assertCompileError([
            ("m.lila", """
            module Outer
            module M {
                struct InnerHidden { x: Int }
                public func leak() -> InnerHidden { return InnerHidden(x: 1) }
            }
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "Outer.M.leak", type: "Outer.M.InnerHidden"))
        }

        // Rejected: inferred `public let` constant exposing `private` type
        await assertCompileError([
            ("m.lila", """
            module M
            struct Hidden { x: Int }
            public let leaked := Hidden(x: 5)
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "M.leaked", type: "M.Hidden"))
        }

        // Rejected: `public` object field exposing `private` type
        await assertCompileError([
            ("m.lila", """
            module M
            struct Hidden { x: Int }
            public object Pub {
                public let bad: Hidden
            }
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "M.Pub", type: "M.Hidden"))
        }

        // Rejected: `public alias` exposing `private` type or function
        await assertCompileError([
            ("m.lila", """
            module M
            func secret() -> Int = 1
            public alias pubSecret = secret
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "M.pubSecret", type: "M.secret"))
        }
    }

    func testReflectionNamesAndConcurrencyWithModules() async throws {
        let mod = ("geo.lila", """
        module Math.Geo

        public struct Vec {
            x: Int
            y: Int
        }

        public object SecretHolder {
            isolated var val: Int := 21
            private var bonus: Int := 21
            @pure public func total() -> Int = self.val + self.bonus
        }

        @pure public func doubleIt(h: SecretHolder) -> Int {
            return h.total()
        }
        """)
        let main = ("main.lila", """
        struct Local { a: Int }

        comptime {
            if reflect.name(Math.Geo.Vec) != "Math.Geo.Vec" {
                compileError("expected qualified name for module type")
            }
            if reflect.name(Local) != "Local" {
                compileError("expected simple name for entry type")
            }
            if reflect.fields(Math.Geo.SecretHolder).count() != 2 {
                compileError("reflect.fields should see private and isolated fields")
            }
            if reflect.params(Math.Geo.doubleIt)[0].name() != "h" {
                compileError("reflect.params should work on qualified function")
            }
        }

        func main() {
            let h := Math.Geo.SecretHolder()
            let t := LiThreads.launch(invocation Math.Geo.doubleIt(h))
            println(LiThreads.join(takes t))
        }
        """)
        try await assertEqualAsync(try await runFiles([mod, main]), "42\n")
    }

    // MARK: - 4. Name Resolution, Qualified Access & `open`

    func testQualifiedAccessAndOpenAcrossAllConstructs() async throws {
        let lib = ("lib.lila", """
        module Lib

        public typespec Measurable = object {
            func size() -> Int
        }

        public newtype Score = Int

        public union Outcome<T, E> =
            | Ok(value: T)
            | Err(error: E)

        public struct Pair<A, B> {
            first: A
            second: B
        }

        public object Meter implements Measurable {
            public let n: Int
            public func size() -> Int = self.n
        }

        public func measure<T: Measurable>(x: T) -> Int = x.size()
        public alias NumScore = Score
        """)

        let main = ("main.lila", """
        func checkOutcome(o: Lib.Outcome<Int, String>) -> Int {
            match o {
                Lib.Outcome.Ok(v) => { return v }
                Err(_) => { return -1 }
            }
        }

        func main() {
            let s := Lib.NumScore(10)
            let p := Lib.Pair<Int, String>(Int(s), "hi")
            let m := Lib.Meter(n: p.first)
            let ok := Lib.Outcome<Int, String>.Ok(Lib.measure<Lib.Meter>(m))
            println(checkOutcome(ok))

            open Lib
            let ok2: Outcome<Int, String> := Ok(99)
            println(checkOutcome(ok2))
        }
        """)
        try await assertEqualAsync(try await runFiles([lib, main]), "10\n99\n")
    }

    func testOpenScopingNonTransitivityAmbiguityAndShadowing() async throws {
        let mods = [
            ("a.lila", """
            module A
            public let x := 10
            public module Sub {
                public func subFn() -> Int = 77
            }
            """),
            ("b.lila", """
            module B
            open A
            public let x := 20
            public func fromB() -> Int = A.x
            """),
        ]

        // `open B` does NOT transitively open `A` (`Sub` not in scope)
        await assertCompileError(mods + [
            ("main.lila", "open B\nfunc main() { println(Sub.subFn()) }"),
        ]) { err in
            XCTAssertEqual(err, .undefinedVariable("Sub"))
        }

        // `open` path cannot rely on another `open` (`open Sub` after `open A` fails!)
        await assertCompileError([
            mods[0],
            ("main.lila", "open A\nopen Sub\nfunc main() {}"),
        ]) { err in
            XCTAssertEqual(err, .invalidOpenPath("Sub"))
        }

        // Unused ambiguity on `open` is NOT an error
        let unusedCollision = mods + [
            ("main.lila", """
            open A
            open B
            func main() {
                println(A.x + B.x)
            }
            """),
        ]
        try await assertEqualAsync(try await runFiles(unusedCollision), "30\n")

        // Using ambiguous opened name IS an error
        await assertCompileError(mods + [
            ("main.lila", "open A\nopen B\nfunc main() { println(x) }"),
        ]) { err in
            guard case .ambiguousName(let name, _) = err else {
                XCTFail("expected ambiguousName, got \(err)")
                return
            }
            XCTAssertEqual(name, "x")
        }

        // Entry-file declaration + opened name ambiguity
        await assertCompileError([
            mods[0],
            ("main.lila", "open A\nlet x := 5\nfunc main() { println(x) }"),
        ]) { err in
            guard case .ambiguousName(let name, _) = err else {
                XCTFail("expected ambiguousName, got \(err)")
                return
            }
            XCTAssertEqual(name, "x")
        }

        // Local variable and parameter cleanly shadow outer `open`
        let localShadow = [
            mods[0],
            ("main.lila", """
            open A
            func f(x: Int) -> Int {
                let y := x + 1
                if true {
                    let x := 100
                    return x + y
                }
                return y
            }
            func main() {
                println(f(5))
                println(x)
            }
            """),
        ]
        try await assertEqualAsync(try await runFiles(localShadow), "106\n10\n")

        // Local binding, parameter, `for` var, and `match` binding cannot collide with visible module
        await assertCompileError([
            mods[0],
            ("main.lila", "func main() { let A := 1 }"),
        ]) { err in
            XCTAssertEqual(err, .nameShadowsModule(name: "A", module: "A"))
        }
        await assertCompileError([
            mods[0],
            ("main.lila", "func f(A: Int) {}\nfunc main() {}"),
        ]) { err in
            XCTAssertEqual(err, .nameShadowsModule(name: "A", module: "A"))
        }
        await assertCompileError([
            mods[0],
            ("main.lila", "func main() { for A in 1..2 {} }"),
        ]) { err in
            XCTAssertEqual(err, .nameShadowsModule(name: "A", module: "A"))
        }
        await assertCompileError([
            mods[0],
            ("main.lila", """
            union U = | One(v: Int)
            func main() {
                let u := One(1)
                match u {
                    One(A) => { println(A) }
                }
            }
            """),
        ]) { err in
            XCTAssertEqual(err, .nameShadowsModule(name: "A", module: "A"))
        }

        // Module used as value or type
        await assertCompileError([
            mods[0],
            ("main.lila", "func main() { let y := A }"),
        ]) { err in
            XCTAssertEqual(err, .moduleUsedAsValue("A"))
        }
        await assertCompileError([
            mods[0],
            ("main.lila", "func main() { let y: A := 1 }"),
        ]) { err in
            XCTAssertEqual(err, .moduleUsedAsType("A"))
        }
    }

    func testModuleScopeOpenAppliesForwardToModuleAndNestedModules() async throws {
        let src = """
        module M {
            public func callHelper() -> Int {
                return helper()
            }

            public module Inner {
                public func innerCall() -> Int {
                    return helper() + 1
                }
            }

            open Tools
        }

        module Tools {
            public func helper() -> Int = 41
        }

        func main() {
            println(M.callHelper())
            println(M.Inner.innerCall())
        }
        """
        try await assertEqualAsync(try await runFiles([("main.lila", src)]), "41\n42\n")
    }

    // MARK: - 5. Forward References, Module Constants & Entry Globals

    func testForwardReferencesAndModuleConstantsAcrossFiles() async throws {
        let a = ("a.lila", """
        module ConstA
        public let first := ConstB.second + helper(3)
        func helper(n: Int) -> Int = n * 2
        """)
        let b = ("b.lila", """
        module ConstB
        public let second := 10
        """)
        let main = ("main.lila", """
        var entryMutable := 100

        @sideEffects(State)
        func bump() -> Int {
            entryMutable := entryMutable + ConstA.first
            return entryMutable
        }

        func main() {
            println(ConstA.first)
            println(bump())
        }
        """)
        try await assertEqualAsync(try await runFiles([a, b, main]), "16\n116\n")

        // Cycle between module constants rejected
        await assertCompileError([
            ("a.lila", "module A\npublic let x := B.y + 1"),
            ("b.lila", "module B\npublic let y := A.x + 1"),
            ("main.lila", "func main() {}"),
        ]) { err in
            guard case .circularConstant = err else {
                XCTFail("expected circularConstant, got \(err)")
                return
            }
        }

        // Indirect cycle through function rejected
        await assertCompileError([
            ("a.lila", """
            module A
            public let x := f() + 1
            func f() -> Int = x
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            guard case .circularConstant = err else {
                XCTFail("expected circularConstant, got \(err)")
                return
            }
        }

        // Module-level `var` rejected
        await assertCompileError([
            ("a.lila", "module A\nvar state := 0"),
            ("main.lila", "func main() {}"),
        ]) { err in
            XCTAssertEqual(err, .moduleLevelVarNotSupported("state"))
        }

        // Non-compile-time-evaluable initializer for module-level `let` rejected
        await assertCompileError([
            ("a.lila", """
            module A
            @sideEffects(IO.Console)
            func sideEffect() -> Int {
                println("hi")
                return 1
            }
            let bad := sideEffect()
            """),
            ("main.lila", "func main() {}"),
        ]) { err in
            guard case .comptimeUnsupportedOperation = err else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }
    }

    // MARK: - 6. REPL with Modules

    func testREPLWithNestedModulesAndOpen() async throws {
        let env = LilaEnvironment()
        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: """
            module Math {
                public let piInt := 3
                public func add(a: Int, b: Int) -> Int = a + b
            }
            """,
            environment: env
        )
        let r1 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "Math.add(Math.piInt, 4)",
            environment: env
        )
        XCTAssertEqual(r1.output, "7\n")

        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "open Math",
            environment: env
        )
        let r2 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "add(piInt, 10)",
            environment: env
        )
        XCTAssertEqual(r2.output, "13\n")

        await assertThrowsAsync(try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "module FileHeaderNotAllowed",
            environment: env
        ))
    }
}
