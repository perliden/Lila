import XCTest
@testable import LilaCompiler

final class LilaModuleTests: LilaTestCase {
    private func runFiles(_ files: [(String, String)]) async throws -> String {
        let sources = files.map { LilaSourceFile(name: $0.0, source: $0.1) }
        return try await LilaRunner.runAndCaptureOutput(files: sources)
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

        fn main() {
            println(calculateMean(10, 20))
            println(Math.Geometry.square(5))
        }
        """)
        let stats = ("stats.lila", """
        // Leading comment before file-level module header
        module Math

        public module Statistics {
            public fn calculateMean(a: Int, b: Int) -> Int {
                return (a + b) div 2
            }
        }

        public module Geometry {
            public fn square(x: Int) -> Int {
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

        public fn value() -> Int = 42
        """)
        let app = ("app.lila", """
        fn main() {
            println(Alpha.Beta.value())
        }
        """)
        try await assertEqualAsync(try await runFiles([lib, app]), "42\n")

        // Private file-level module header rejected
        await assertCompileError([
            ("bad.lila", "private module Secret\npublic fn x() -> Int = 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .privateFileLevelModule("Secret"))
        }

        // Multiple entry files rejected
        await assertCompileError([
            ("a.lila", "fn helper() -> Int = 1"),
            ("b.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .multipleEntryFiles(["a.lila", "b.lila"]))
        }

        // No entry file rejected on `run`
        await assertCompileError([
            ("lib.lila", "module Lib\npublic fn f() -> Int = 1"),
        ]) { err in
            XCTAssertEqual(err, .noEntryFile)
        }

        // Check-only over library modules without entry file succeeds
        try LilaRunner.checkOnly(files: [
            LilaSourceFile(name: "lib1.lila", source: "module LibA\npublic fn a() -> Int = 1"),
            LilaSourceFile(name: "lib2.lila", source: "module LibB\npublic fn b() -> Int = LibA.a() + 1"),
        ])

        // Entry file missing `main`
        await assertCompileError([
            ("main.lila", "fn notMain() -> Int = 1"),
        ]) { err in
            XCTAssertEqual(err, .missingEntryPoint("main"))
        }

        // `main` cannot be an alias, constant, type, or imported via `open`
        await assertCompileError([
            ("main.lila", "fn start() {}\nalias main = start"),
        ]) { err in
            guard case .invalidEntryPoint = err.kind else {
                XCTFail("expected invalidEntryPoint, got \(err)")
                return
            }
        }
        await assertCompileError([
            ("main.lila", "let main := 42"),
        ]) { err in
            guard case .invalidEntryPoint = err.kind else {
                XCTFail("expected invalidEntryPoint, got \(err)")
                return
            }
        }
        await assertCompileError([
            ("mod.lila", "module Mod\npublic fn main() {}"),
            ("main.lila", "open Mod"),
        ]) { err in
            XCTAssertEqual(err, .missingEntryPoint("main"))
        }
    }

    func testImplicitParentAndSiblingSubmodulesAcrossFiles() async throws {
        let stats = ("stats.lila", "module Math.Statistics\npublic fn a() -> Int = 1")
        let prob = ("prob.lila", "module Math.Probability\npublic fn b() -> Int = 2")
        let main = ("main.lila", """
        fn main() {
            println(Math.Statistics.a() + Math.Probability.b())
        }
        """)
        try await assertEqualAsync(try await runFiles([stats, prob, main]), "3\n")
        try await assertEqualAsync(try await runFiles([prob, stats, main]), "3\n")
    }

    // MARK: - 2. Parse Rules, Nested Modules & Dotted Paths

    func testBracelessHeaderPlacementAndSameLineBraceParseErrors() throws {
        assertParseError("module A\n{\n fn f() {} \n}", messageContaining: "opening '{' of module 'A' must be on the same line as 'module'", expectedLine: 2, expectedColumn: 1, file: #filePath, line: #line)


        assertParseError("fn f() {}\nmodule A", messageContaining: "braceless module 'A' is only allowed as the first declaration in a file", expectedLine: 2, expectedColumn: 1, file: #filePath, line: #line)


        assertParseError("module Outer {\n module Inner\n fn f() {} \n}", messageContaining: "braceless module 'Inner' is only allowed as the first declaration in a file", expectedLine: 2, expectedColumn: 2, file: #filePath, line: #line)


        assertParseError("fn f() {\n module Inner\n}", messageContaining: "braceless module 'Inner' is only allowed as the first declaration in a file", expectedLine: 2, expectedColumn: 2, file: #filePath, line: #line)


    }

    func testNestedModulesDottedPathsAndStructuralErrors() async throws {
        // Dotted nested module `public module A.B { ... }` makes both A and B public
        let nestedPublic = """
        module Outer {
            public module A.B {
                public fn val() -> Int = 99
            }
            public fn call() -> Int = A.B.val()
        }
        fn main() {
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
                    public fn val() -> Int = 99
                }
                public fn call() -> Int = A.B.val()
            }
            fn main() {}
            """),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleModule("Outer.A.B"))
        }

        // Accessing `Outer.A.B.val()` from outside fails because `A` is private
        await assertCompileError([
            ("main.lila", """
            module Outer {
                module A.B {
                    public fn val() -> Int = 99
                }
            }
            fn main() {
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
                module Internal.A { public fn f() -> Int = 1 }
                module Internal.B { public fn g() -> Int = 2 }
            }
            fn main() {}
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
            fn main() {}
            """),
        ]) { err in
            guard case .nameShadowsModule = err.kind else {
                XCTFail("expected nameShadowsModule, got \(err)")
                return
            }
        }

        // Module cannot be declared inside a function
        await assertCompileError([
            ("main.lila", """
            fn main() {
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

        fn internalHelper() -> Int = 7

        module Helpers {
            public fn assist() -> Int {
                return internalHelper() + 3
            }
        }

        public module Algorithms {
            open Helpers

            public fn calculate() -> Int {
                return internalHelper() + assist()
            }
        }
        """)
        let mainFile = ("main.lila", """
        fn main() {
            println(Statistics.Algorithms.calculate())
        }
        """)
        try await assertEqualAsync(try await runFiles([statsFile, mainFile]), "17\n")

        // Outside code cannot access private nested module `Helpers` or `internalHelper`
        await assertCompileError([
            statsFile,
            ("main.lila", "fn main() { println(Statistics.Helpers.assist()) }"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleModule("Statistics.Helpers"))
        }

        await assertCompileError([
            statsFile,
            ("main.lila", "fn main() { println(Statistics.internalHelper()) }"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleDeclaration("Statistics.internalHelper"))
        }

        // `open` cannot bypass visibility
        await assertCompileError([
            statsFile,
            ("main.lila", "open Statistics\nfn main() { println(internalHelper()) }"),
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

            public fn sumWith(other: Vault) -> Int {
                return self.secret + self.shared + other.shared + self.key.code
            }
        }

        public fn readPublic(v: Vault) -> String {
            return v.tag
        }
        """)

        let okMain = ("main.lila", """
        fn main() {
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
            public fn peek(b: Box) -> Int {
                return b.x
            }
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleMember(type: "M.Box", member: "x"))
        }

        // `isolated` field still rejects non-self access even inside the same object
        await assertCompileError([
            ("bad.lila", """
            module M
            public object Box {
                isolated var x: Int := 1
                public fn peek(other: Box) -> Int {
                    return other.x
                }
            }
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .isolationError = err.kind else {
                XCTFail("expected isolationError, got \(err)")
                return
            }
        }
    }

    // MARK: - 3.1 Effective Visibility & 3.3 Reflection

    func testPublicSignatureEffectiveVisibilityRule() async throws {
        // Allowed: `public fn` inside `private` nested module `M` using a type `private` to `M`'s parent
        let allowed = """
        module Outer {
            struct ParentPrivate { x: Int }

            module M {
                public fn make() -> ParentPrivate {
                    return ParentPrivate(x: 42)
                }
            }

            public fn run() -> Int {
                return M.make().x
            }
        }
        fn main() {
            println(Outer.run())
        }
        """
        try await assertEqualAsync(try await runFiles([("main.lila", allowed)]), "42\n")

        // Rejected: `public fn` in `public` module exposing `private` struct
        await assertCompileError([
            ("m.lila", """
            module M
            struct Hidden { x: Int }
            public fn leak() -> Hidden { return Hidden(x: 1) }
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "M.leak", type: "M.Hidden"))
        }

        // Rejected: `public fn` inside `private` nested module `M` exposing type `private` to `M` itself
        await assertCompileError([
            ("m.lila", """
            module Outer
            module M {
                struct InnerHidden { x: Int }
                public fn leak() -> InnerHidden { return InnerHidden(x: 1) }
            }
            """),
            ("main.lila", "fn main() {}"),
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
            ("main.lila", "fn main() {}"),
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
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .publicSignatureExposesLessVisibleType(declaration: "M.Pub", type: "M.Hidden"))
        }

        // Rejected: `public alias` exposing `private` type or function
        await assertCompileError([
            ("m.lila", """
            module M
            fn secret() -> Int = 1
            public alias pubSecret = secret
            """),
            ("main.lila", "fn main() {}"),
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
            @sideEffects(Pure) public fn total() -> Int = self.val + self.bonus
        }

        @sideEffects(Pure) public fn doubleIt(h: SecretHolder) -> Int {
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

        fn main() {
            let h := Math.Geo.SecretHolder()
            let t := std.threads.launch(invocation Math.Geo.doubleIt(h))
            println(std.threads.join(take t))
        }
        """)
        try await assertEqualAsync(try await runFiles([mod, main]), "42\n")
    }

    // MARK: - 4. Name Resolution, Qualified Access & `open`

    func testQualifiedAccessAndOpenAcrossAllConstructs() async throws {
        let lib = ("lib.lila", """
        module Lib

        public typespec Measurable = object {
            fn size() -> Int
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
            public fn size() -> Int = self.n
        }

        public fn measure<T: Measurable>(x: T) -> Int = x.size()
        public alias NumScore = Score
        """)

        let main = ("main.lila", """
        fn checkOutcome(o: Lib.Outcome<Int, String>) -> Int {
            match o {
                Lib.Outcome.Ok(v) => { return v }
                Err(_) => { return -1 }
            }
        }

        fn main() {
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
                public fn subFn() -> Int = 77
            }
            """),
            ("b.lila", """
            module B
            open A
            public let x := 20
            public fn fromB() -> Int = A.x
            """),
        ]

        // `open B` does NOT transitively open `A` (`Sub` not in scope)
        await assertCompileError(mods + [
            ("main.lila", "open B\nfn main() { println(Sub.subFn()) }"),
        ]) { err in
            XCTAssertEqual(err, .undefinedVariable("Sub"))
        }

        // `open` path cannot rely on another `open` (`open Sub` after `open A` fails!)
        await assertCompileError([
            mods[0],
            ("main.lila", "open A\nopen Sub\nfn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .invalidOpenPath("Sub"))
        }

        // Unused ambiguity on `open` is NOT an error
        let unusedCollision = mods + [
            ("main.lila", """
            open A
            open B
            fn main() {
                println(A.x + B.x)
            }
            """),
        ]
        try await assertEqualAsync(try await runFiles(unusedCollision), "30\n")

        // Using ambiguous opened name IS an error
        await assertCompileError(mods + [
            ("main.lila", "open A\nopen B\nfn main() { println(x) }"),
        ]) { err in
            guard case .ambiguousName(let name, _) = err.kind else {
                XCTFail("expected ambiguousName, got \(err)")
                return
            }
            XCTAssertEqual(name, "x")
        }

        // Entry-file declaration + opened name ambiguity
        await assertCompileError([
            mods[0],
            ("main.lila", "open A\nlet x := 5\nfn main() { println(x) }"),
        ]) { err in
            guard case .ambiguousName(let name, _) = err.kind else {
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
            fn f(x: Int) -> Int {
                let y := x + 1
                if true {
                    let x := 100
                    return x + y
                }
                return y
            }
            fn main() {
                println(f(5))
                println(x)
            }
            """),
        ]
        try await assertEqualAsync(try await runFiles(localShadow), "106\n10\n")

        // Local binding, parameter, `for` var, and `match` binding CAN shadow visible module in expression position
        let localShadowsModule = [
            mods[0],
            ("main.lila", """
            union U = | One(v: Int)
            fn f(A: Int) -> Int = A + 1
            fn main() {
                let A := 10
                println(A)
                println(f(20))
                var total := 0
                for A in 1..3 {
                    total := total + A
                }
                println(total)
                let u := One(7)
                match u {
                    One(A) => { println(A) }
                }
            }
            """),
        ]
        try await assertEqualAsync(try await runFiles(localShadowsModule), "10\n21\n6\n7\n")

        // Module-level declaration still CANNOT shadow visible module
        await assertCompileError([
            mods[0],
            ("app.lila", "module App\npublic fn A() -> Int = 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .nameShadowsModule(name: "A", module: "A"))
        }

        // Module used as value or type
        await assertCompileError([
            mods[0],
            ("main.lila", "fn main() { let y := A }"),
        ]) { err in
            XCTAssertEqual(err, .moduleUsedAsValue("A"))
        }
        await assertCompileError([
            mods[0],
            ("main.lila", "fn main() { let y: A := 1 }"),
        ]) { err in
            XCTAssertEqual(err, .moduleUsedAsType("A"))
        }
    }

    func testModuleScopeOpenAppliesForwardToModuleAndNestedModules() async throws {
        let src = """
        module M {
            public fn callHelper() -> Int {
                return helper()
            }

            public module Inner {
                public fn innerCall() -> Int {
                    return helper() + 1
                }
            }

            open Tools
        }

        module Tools {
            public fn helper() -> Int = 41
        }

        fn main() {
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
        @sideEffects(Pure)
        fn helper(n: Int) -> Int = n * 2
        """)
        let b = ("b.lila", """
        module ConstB
        public let second := 10
        """)
        let main = ("main.lila", """
        var entryMutable := 100

        @sideEffects(Globals)
        fn bump() -> Int {
            entryMutable := entryMutable + ConstA.first
            return entryMutable
        }

        fn main() {
            println(ConstA.first)
            println(bump())
        }
        """)
        try await assertEqualAsync(try await runFiles([a, b, main]), "16\n116\n")

        // Cycle between module constants rejected
        await assertCompileError([
            ("a.lila", "module A\npublic let x := B.y + 1"),
            ("b.lila", "module B\npublic let y := A.x + 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .circularConstant = err.kind else {
                XCTFail("expected circularConstant, got \(err)")
                return
            }
        }

        // Indirect cycle through function rejected
        await assertCompileError([
            ("a.lila", """
            module A
            public let x := f() + 1
            fn f() -> Int = x
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .circularConstant = err.kind else {
                XCTFail("expected circularConstant, got \(err)")
                return
            }
        }

        // Module-level `var` rejected
        await assertCompileError([
            ("a.lila", "module A\nvar state := 0"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .moduleLevelVarNotSupported("state"))
        }

        // Non-compile-time-evaluable initializer for module-level `let` rejected
        await assertCompileError([
            ("a.lila", """
            module A
            @sideEffects(IO.Console, Blocking)
            fn sideEffect() -> Int {
                println("hi")
                return 1
            }
            let bad := sideEffect()
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }
    }

    // MARK: - 6. REPL with Modules

    func testREPLWithNestedModulesAndOpen() async throws {
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            module Math {
                public let piInt := 3
                public fn add(a: Int, b: Int) -> Int = a + b
            }
            """,
            session: env
        )
        let r1 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "Math.add(Math.piInt, 4)",
            session: env
        )
        XCTAssertEqual(r1.output, "7\n")

        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "open Math",
            session: env
        )
        let r2 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "add(piInt, 10)",
            session: env
        )
        XCTAssertEqual(r2.output, "13\n")

        await assertThrowsAsync(try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "module FileHeaderNotAllowed",
            session: env
        ))
    }

    // MARK: - 7. Multi-File Logical Module Merging, File-Scoped Open, Local Shadowing & Directory Discovery

    func testMultiFileSameModuleMergingCrossFilePrivacyForwardRefsAndReflectName() async throws {
        let listFile = ("collection/list.lila", """
        module collection

        fn nextCapacity(current: Int) -> Int {
            if current == 0 { return 4 }
            return current * 2
        }

        public struct List {
            size: Int
        }

        public fn listWithDefaultCap() -> Int {
            return defaultDictCap() + 1
        }
        """)
        let dictFile = ("collection/dictionary.lila", """
        module collection

        public let baseSize := secretBase + 2
        let secretBase := 8

        public fn defaultDictCap() -> Int {
            return nextCapacity(0)
        }
        """)
        let algoFile = ("collection/algorithms.lila", """
        module collection

        public fn doubleListSize(l: List) -> Int {
            return nextCapacity(l.size) + baseSize
        }
        """)
        let mainFile = ("main.lila", """
        comptime {
            if reflect.name(collection.List) != "collection.List" {
                compileError("filename must not appear in qualified name")
            }
        }

        fn main() {
            let l := collection.List(size: 5)
            println(collection.doubleListSize(l))
            println(collection.listWithDefaultCap())
        }
        """)
        try await assertEqualAsync(try await runFiles([listFile, dictFile, algoFile, mainFile]), "20\n5\n")
        try await assertEqualAsync(try await runFiles([algoFile, mainFile, dictFile, listFile]), "20\n5\n")

        // Duplicate declaration across two files of the same module rejected (even if private)
        await assertCompileError([
            ("a.lila", "module collection\nfn helper() -> Int = 1"),
            ("b.lila", "module collection\nfn helper() -> Int = 2"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .duplicateDeclaration("helper"))
        }

        // Cross-file circular module constants detected across merged files
        await assertCompileError([
            ("a.lila", "module collection\npublic let x := y + 1"),
            ("b.lila", "module collection\npublic let y := x + 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .circularConstant = err.kind else {
                XCTFail("expected circularConstant, got \(err)")
                return
            }
        }
    }

    func testImplicitParentAndInlineNestedModuleMergingAndConflicts() async throws {
        // Explicit parent file + child files in any order, descendant accessing parent's private helper
        let parentFile = ("math/constants.lila", """
        module math

        fn internalScale() -> Int = 10

        public module extra {
            public fn value() -> Int = internalScale() + 1
        }
        """)
        let statsFile = ("math/statistics/mean.lila", """
        module math.statistics

        public fn scaledMean(a: Int, b: Int) -> Int {
            return ((a + b) div 2) * internalScale()
        }
        """)
        let mainFile = ("main.lila", """
        fn main() {
            println(math.statistics.scaledMean(4, 6))
            println(math.extra.value())
        }
        """)
        try await assertEqualAsync(try await runFiles([statsFile, parentFile, mainFile]), "50\n11\n")

        // File-level `module math.statistics` merges cleanly with inline `public module statistics { ... }` in `module math`
        let inlinePublicParent = ("math/base.lila", """
        module math

        public module statistics {
            public fn fromInline() -> Int = 7
        }
        """)
        let fileChild = ("math/statistics/extra.lila", """
        module math.statistics

        public fn combined() -> Int = fromInline() + 5
        """)
        let mergeMain = ("main.lila", """
        fn main() {
            println(math.statistics.fromInline())
            println(math.statistics.combined())
        }
        """)
        try await assertEqualAsync(try await runFiles([inlinePublicParent, fileChild, mergeMain]), "7\n12\n")

        // Visibility conflict: inline `private` module collides with file-level `public` module
        await assertCompileError([
            ("math/base.lila", """
            module math
            module statistics {
                public fn secret() -> Int = 1
            }
            """),
            ("math/statistics/extra.lila", "module math.statistics\npublic fn pub() -> Int = 2"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .moduleVisibilityConflict(module: "math.statistics"))
        }

        // Visibility conflict via implicit parent: inline `private` module collides with implicit public parent of `math.statistics.sub`
        await assertCompileError([
            ("math/base.lila", """
            module math
            module statistics {
                public fn secret() -> Int = 1
            }
            """),
            ("math/statistics/sub/leaf.lila", "module math.statistics.sub\npublic fn leaf() -> Int = 2"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .moduleVisibilityConflict(module: "math.statistics"))
        }

        // Duplicate inline `module { ... }` across two files of the same module rejected
        await assertCompileError([
            ("math/a.lila", "module math\npublic module helpers { public fn a() -> Int = 1 }"),
            ("math/b.lila", "module math\npublic module helpers { public fn b() -> Int = 2 }"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .duplicateDeclaration("helpers"))
        }

        // File-level dotted path cannot shadow an ancestor segment (`module math.math`)
        await assertCompileError([
            ("bad.lila", "module math.math\npublic fn f() -> Int = 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .nameShadowsModule(name: "math", module: "math"))
        }
    }

    func testFileScopedOpenDoesNotLeakAcrossSiblingFilesOrSubmoduleFiles() async throws {
        let tools = ("tools.lila", """
        module tools
        public fn magic() -> Int = 42
        """)
        let mean = ("math/statistics/mean.lila", """
        module math.statistics
        open tools

        public fn fromMean() -> Int = magic()

        public module nested {
            public fn fromNested() -> Int = magic() + 1
        }
        """)
        let varianceOk = ("math/statistics/variance.lila", """
        module math.statistics
        public fn fromVarianceQualified() -> Int = tools.magic() + 2
        """)
        let mainOk = ("main.lila", """
        fn main() {
            println(math.statistics.fromMean())
            println(math.statistics.nested.fromNested())
            println(math.statistics.fromVarianceQualified())
        }
        """)
        try await assertEqualAsync(try await runFiles([tools, mean, varianceOk, mainOk]), "42\n43\n44\n")

        // `open tools` in `mean.lila` must NOT leak into `variance.lila`
        await assertCompileError([
            tools,
            mean,
            ("math/statistics/variance.lila", """
            module math.statistics
            public fn bad() -> Int = magic()
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .undefinedFunction("magic"))
        }

        // `open tools` in parent file `math/base.lila` must NOT leak into separate child file `math/statistics/child.lila`
        await assertCompileError([
            tools,
            ("math/base.lila", "module math\nopen tools\npublic fn p() -> Int = magic()"),
            ("math/statistics/child.lila", "module math.statistics\npublic fn c() -> Int = magic()"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .undefinedFunction("magic"))
        }
    }

    func testLocalShadowingOfModuleNamesPreservesTypeResolution() async throws {
        let colFile = ("collection/list.lila", """
        module collection

        public struct List {
            count: Int
        }

        public fn makeList(n: Int) -> List = List(count: n)
        """)
        let mathFile = ("math/ops.lila", """
        module math

        public module sub {
            public let k := 3
        }

        public fn addOne(x: Int) -> Int = x + 1
        """)
        let mainFile = ("main.lila", """
        open math

        fn inspect(collection: collection.List) -> Int {
            return collection.count
        }

        fn scaleWith<comptime math: Int>(v: Int) -> Int {
            return v * math
        }

        fn main() {
            let list := collection.makeList(7)
            let collection := 100
            let typedVar: collection.List := list
            println(collection + inspect(typedVar))

            var math := 5
            println(math)

            let sub := 9
            println(sub)

            fn localShadow() -> Int {
                fn math() -> Int = 12
                return math()
            }
            println(localShadow())
            println(scaleWith<4>(3))
        }
        """)
        try await assertEqualAsync(try await runFiles([colFile, mathFile, mainFile]), "107\n5\n9\n12\n12\n")
    }

    func testDirectoryDiscoveryAndDirectoryModuleMismatchWarnings() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lila-mod-test-\(UUID().uuidString)")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        func writeTempFile(_ relPath: String, _ content: String) throws {
            let url = tempRoot.appendingPathComponent(relPath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }

        // 1. Matching directory layout -> zero warnings
        let cleanDir = tempRoot.appendingPathComponent("clean_proj")
        try writeTempFile("clean_proj/collection/list.lila", """
        module collection
        public struct List { size: Int }
        """)
        try writeTempFile("clean_proj/math/statistics/mean.lila", """
        module math.statistics
        public fn mean2(a: Int, b: Int) -> Int = (a + b) div 2
        """)
        try writeTempFile("clean_proj/main.lila", """
        fn main() {
            let l := collection.List(size: 3)
            println(l.size + math.statistics.mean2(10, 20))
        }
        """)

        let cleanLoaded = try LilaModuleLoader.loadSourceFiles(from: [cleanDir.path])
        let cleanResult = try await LilaRunner.runAndCaptureOutputWithWarnings(
            files: cleanLoaded.files,
            sourceRoot: cleanLoaded.sourceRoot
        )
        XCTAssertEqual(cleanResult.output, "18\n")
        XCTAssertTrue(cleanResult.warnings.isEmpty, "Expected no warnings, got: \(cleanResult.warnings)")

        // 2. Mismatched directory layout -> still compiles and runs, emits directory-mismatch warning
        let mismatchDir = tempRoot.appendingPathComponent("mismatch_proj")
        try writeTempFile("mismatch_proj/math/wrong_dir/mean.lila", """
        module math.statistics
        public fn mean2(a: Int, b: Int) -> Int = (a + b) div 2
        """)
        try writeTempFile("mismatch_proj/main.lila", """
        fn main() {
            println(math.statistics.mean2(4, 8))
        }
        """)

        let mismatchLoaded = try LilaModuleLoader.loadSourceFiles(from: [mismatchDir.path])
        let mismatchResult = try await LilaRunner.runAndCaptureOutputWithWarnings(
            files: mismatchLoaded.files,
            sourceRoot: mismatchLoaded.sourceRoot
        )
        XCTAssertEqual(mismatchResult.output, "6\n")
        XCTAssertEqual(mismatchResult.warnings.count, 1)
        XCTAssertTrue(mismatchResult.warnings[0].message.contains("math.statistics"))
        XCTAssertTrue(mismatchResult.warnings[0].message.contains("math/wrong_dir/mean.lila"))
        XCTAssertTrue(mismatchResult.warnings[0].message.contains("math/statistics/"))

        // 3. Recursive stdlib discovery picks up `.lila` files in nested subdirectories
        let stdDir = tempRoot.appendingPathComponent("custom_stdlib")
        try writeTempFile("custom_stdlib/std/prelude/prelude.lila", """
        module std.prelude
        @sideEffects(IO.Console, Blocking)
        public fn println<T>(value: T) -> Void {
            __ioWriteLine(__formatValue<T>(value))
        }
        """)
        try writeTempFile("custom_stdlib/extra/math_helpers.lila", """
        module extra.math_helpers
        public fn triple(x: Int) -> Int = x * 3
        """)
        let stdUser = [LilaSourceFile(name: "main.lila", source: """
        fn main() {
            println(extra.math_helpers.triple(7))
        }
        """)]
        let stdOut = try await LilaRunner.runAndCaptureOutput(files: stdUser, stdlibPath: stdDir.path)
        XCTAssertEqual(stdOut, "21\n")
    }

    // MARK: - 11. Reserved `std`, Aliasing, Selective Open, Re-exports, Private Submodules, Fileprivate & Prelude

    func testReservedStdNamespaceRejectedInUserCode() async throws {
        await assertCompileError([
            ("bad_std.lila", "module std\npublic fn f() -> Int = 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .reservedModuleName("std"))
        }

        await assertCompileError([
            ("bad_sub.lila", "module std.custom\npublic fn f() -> Int = 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .reservedModuleName("std"))
        }

        await assertCompileError([
            ("main.lila", "module std { public fn f() -> Int = 1 }\nfn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .reservedModuleName("std"))
        }
    }

    func testModuleAliasingAndSelectiveOpen() async throws {
        let mod = ("tools.lila", """
        module tools

        public union Color =
            | Red
            | RGB(r: Int, g: Int, b: Int)

        public fn alpha() -> Int = 10
        public fn beta() -> Int = 20
        fn secret() -> Int = 99
        """)

        let mainAlias = ("main.lila", """
        open std.string as str
        open tools as tl

        fn checkLocal() -> Int {
            open tools { alpha as a, beta }
            return a() + beta()
        }

        fn main() {
            open tools { Color }
            let c1 := Color.Red
            let c2 := RGB(1, 2, 3)
            match c1 {
                Red => { println("red") }
                RGB(_, _, _) => { println("rgb") }
            }
            match c2 {
                Red => { println("0") }
                RGB(r, g, b) => { println(r + g + b) }
            }
            println(str.trim("  hi  "))
            println(tl.alpha() + checkLocal())
        }
        """)
        try await assertEqualAsync(try await runFiles([mod, mainAlias]), "red\n6\nhi\n40\n")

        // Module alias must NOT import unqualified members
        await assertCompileError([
            mod,
            ("main.lila", "open tools as tl\nfn main() { println(alpha()) }"),
        ]) { err in
            XCTAssertEqual(err, .undefinedFunction("alpha"))
        }

        // Selective open excludes non-listed items and rejects missing/private items
        await assertCompileError([
            mod,
            ("main.lila", "open tools { alpha }\nfn main() { println(beta()) }"),
        ]) { err in
            XCTAssertEqual(err, .undefinedFunction("beta"))
        }

        await assertCompileError([
            mod,
            ("main.lila", "open tools { missingItem }\nfn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .invalidOpenItem(module: "tools", item: "missingItem"))
        }

        await assertCompileError([
            mod,
            ("main.lila", "open tools { secret }\nfn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleDeclaration("tools.secret"))
        }
    }

    func testPublicOpenReexportsCyclesAndScopeRestrictions() async throws {
        let core = ("core.lila", """
        module core
        public fn addOne(x: Int) -> Int = x + 1
        public fn mulTwo(x: Int) -> Int = x * 2
        fn hiddenCore() -> Int = 7
        """)
        let facade = ("facade.lila", """
        module facade
        public open core { addOne as inc, mulTwo }
        public open core as coreAlias
        """)
        let wrapper = ("wrapper.lila", """
        module wrapper
        public open core
        """)
        let entry = ("main.lila", """
        fn main() {
            println(facade.inc(10))
            println(facade.mulTwo(4))
            println(facade.coreAlias.addOne(5))
            println(wrapper.addOne(20))
        }
        """)
        try await assertEqualAsync(try await runFiles([core, facade, wrapper, entry]), "11\n8\n6\n21\n")

        // Selective public open of a module-private or missing symbol fails
        await assertCompileError([
            core,
            ("bad_facade.lila", "module bad_facade\npublic open core { hiddenCore }"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleDeclaration("core.hiddenCore"))
        }

        await assertCompileError([
            core,
            ("bad_facade2.lila", "module bad_facade2\npublic open core { missingFn }"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .invalidOpenItem(module: "core", item: "missingFn"))
        }

        // Circular `public open` detected cleanly
        await assertCompileError([
            ("a.lila", "module a\npublic open b"),
            ("b.lila", "module b\npublic open a"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .circularReexport = err.kind else {
                XCTFail("expected circularReexport, got \(err)")
                return
            }
        }

        // `public open` forbidden inside block / `where`
        await assertCompileError([
            core,
            ("main.lila", "fn main() { public open core }"),
        ]) { err in
            XCTAssertEqual(err, .publicOpenNotAllowedInScope)
        }
        await assertCompileError([
            core,
            ("main.lila", """
            fn f(x: Int) -> Int = addOne(x)
            where {
                public open core
            }
            fn main() {}
            """),
        ]) { err in
            XCTAssertEqual(err, .whereDeclNotAllowed(kind: "visibility modifier 'public'"))
        }
    }

    func testPrivateFileLevelSubmodulesAndFileprivateVisibility() async throws {
        // 1. File-level `private module parent.child` is visible from `parent`, inaccessible outside
        let parentFile = ("pkg/parent.lila", """
        module pkg
        public fn compute(x: Int) -> Int = pkg.internalHelper.bump(x)
        """)
        let internalFile = ("pkg/internal.lila", """
        private module pkg.internalHelper
        public fn bump(x: Int) -> Int = x + 100
        """)
        let mainOk = ("main.lila", """
        fn main() {
            println(pkg.compute(5))
        }
        """)
        try await assertEqualAsync(try await runFiles([parentFile, internalFile, mainOk]), "105\n")

        await assertCompileError([
            parentFile,
            internalFile,
            ("main.lila", "fn main() { println(pkg.internalHelper.bump(5)) }"),
        ]) { err in
            XCTAssertEqual(err, .inaccessibleModule("pkg.internalHelper"))
        }

        // Single-segment `private module foo` at file level still forbidden
        await assertCompileError([
            ("foo.lila", "private module foo\npublic fn x() -> Int = 1"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .privateFileLevelModule("foo"))
        }

        // 2. `fileprivate` declarations & inline modules: isolated to their file, checked for signature leakage
        let siblingA = ("lib/a.lila", """
        module lib
        fileprivate struct LocalToken {
            code: Int
        }
        fileprivate fn helperA(x: Int) -> Int {
            let t := LocalToken(code: x + 1)
            return t.code * 2
        }
        fileprivate module fileLocalMod {
            public fn ping() -> Int = 7
        }
        public fn apiA(x: Int) -> Int = helperA(x) + fileLocalMod.ping()
        """)
        let siblingB = ("lib/b.lila", """
        module lib
        fileprivate fn helperA(x: Int) -> Int = x + 50
        public fn apiB(x: Int) -> Int = helperA(x)
        """)
        let mainFp = ("main.lila", """
        fn main() {
            println(lib.apiA(3))
            println(lib.apiB(3))
        }
        """)
        try await assertEqualAsync(try await runFiles([siblingA, siblingB, mainFp]), "15\n53\n")

        // Sibling file cannot call `helperA` or `fileLocalMod` from `a.lila`
        await assertCompileError([
            siblingA,
            ("lib/c.lila", "module lib\npublic fn bad() -> Int = helperA(1)"),
            ("main.lila", "fn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .undefinedFunction("helperA"))
        }

        // `fileprivate` forbidden inside struct / object / typespec / where
        await assertThrowsAsync(
            try await runFiles([("main.lila", "struct Bad { fileprivate x: Int }\nfn main() {}")])
        ) { error in
            guard let parseErr = error as? LilaParseError else {
                XCTFail("expected LilaParseError, got \(error)")
                return
            }
            XCTAssertTrue(parseErr.description.contains("fileprivate"))
        }
        await assertThrowsAsync(
            try await runFiles([("main.lila", "object Bad { fileprivate let x: Int := 1 }\nfn main() {}")])
        ) { error in
            guard let parseErr = error as? LilaParseError else {
                XCTFail("expected LilaParseError, got \(error)")
                return
            }
            XCTAssertTrue(parseErr.description.contains("fileprivate"))
        }
        await assertCompileError([
            ("main.lila", "fn f(x: Int) -> Int = g(x) where { fileprivate fn g(y: Int) -> Int = y }\nfn main() {}"),
        ]) { err in
            XCTAssertEqual(err, .whereDeclNotAllowed(kind: "visibility modifier 'fileprivate'"))
        }

        // Signature leakage: module-`private` or `public` fn cannot expose a `fileprivate` type
        await assertCompileError([
            ("lib/leak.lila", """
            module lib
            fileprivate struct Hidden { val: Int }
            fn leakFromModulePrivate(h: Hidden) -> Int = h.val
            """),
            ("main.lila", "fn main() {}"),
        ]) { err in
            guard case .publicSignatureExposesLessVisibleType = err.kind else {
                XCTFail("expected publicSignatureExposesLessVisibleType, got \(err)")
                return
            }
        }
    }

    func testStdlibTrustBoundaryPreludeAndDirectoryAlignment() async throws {
        // 1. User code cannot use `__Buffer<T>` or `__*` intrinsics
        await assertCompileError([
            ("main.lila", "fn main() { let b := __bufAlloc<Int>(2) }"),
        ]) { err in
            guard case .intrinsicRestrictedToStdlib = err.kind else {
                XCTFail("expected intrinsicRestrictedToStdlib, got \(err)")
                return
            }
        }
        await assertCompileError([
            ("main.lila", "fn main() { println(__strLen(\"abc\")) }"),
        ]) { err in
            guard case .intrinsicRestrictedToStdlib = err.kind else {
                XCTFail("expected intrinsicRestrictedToStdlib, got \(err)")
                return
            }
        }
        await assertCompileError([
            ("main.lila", "fn bad(b: __Buffer<Int>) {}\nfn main() {}"),
        ]) { err in
            guard case .intrinsicRestrictedToStdlib = err.kind else {
                XCTFail("expected intrinsicRestrictedToStdlib, got \(err)")
                return
            }
        }

        // 2. `std.prelude` auto-opens Array, FixedArray, assert, assertEq, panic; user symbols shadow cleanly
        let preludeShadow = """
        fn panic(msg: String) -> String = "user:" ++ msg
        fn main() {
            let a := [10, 20]
            assertEq(a.count(), 2)
            assert(a[0] == 10, "ok")
            println(panic("custom"))
        }
        """
        try await assertEqualAsync(try await runFiles([("main.lila", preludeShadow)]), "user:custom\n")

        // 3. Stdlib directory alignment check emits warning for misaligned `std.*` modules
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("LilaStdAlign-\(UUID().uuidString)")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let preludeFile = tempRoot.appendingPathComponent("std/prelude/prelude.lila")
        try fm.createDirectory(at: preludeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        module std.prelude
        @sideEffects(IO.Console, Blocking)
        public fn println<T>(value: T) -> Void {
            __ioWriteLine(__formatValue<T>(value))
        }
        """.write(to: preludeFile, atomically: true, encoding: .utf8)

        let badFile = tempRoot.appendingPathComponent("std/right/wrong.lila")
        try fm.createDirectory(at: badFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "module std.wrong\npublic fn f() -> Int = 1\n".write(to: badFile, atomically: true, encoding: .utf8)

        let alignResult = try await LilaRunner.runAndCaptureOutputWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: "fn main() { println(std.wrong.f()) }")],
            stdlibPath: tempRoot.path
        )
        XCTAssertEqual(alignResult.output, "1\n")
        XCTAssertEqual(alignResult.warnings.count, 1)
        XCTAssertTrue(alignResult.warnings[0].message.contains("std.wrong"))
        XCTAssertTrue(alignResult.warnings[0].message.contains("std/right/wrong.lila"))
    }


    // MARK: - 9. Pattern Identifier Scope Resolution

    func testPatternVariantIdentifiersDoNotShadowArmReferences() async throws {
        let library = ("Mod.lila", """
        module Mod
        public union Shape = | Dot | Circle(r: Int)
        """)
        let entry = ("main.lila", """
        open Mod

        union Outer = | Wrap(v: Shape) | Nothing

        fn main() {
            let s: Shape := Shape.Dot
            match s {
                Dot => {
                    let other := Dot
                    match other {
                        Dot => println("top")
                        Circle(r) => println(r)
                    }
                }
                Circle(r) => { println(r) }
            }

            let o: Outer := Outer.Wrap(Shape.Dot)
            match o {
                Wrap(Dot) => {
                    let other := Dot
                    match other {
                        Dot => println("nested")
                        Circle(r) => println(r)
                    }
                }
                Wrap(Circle(r)) => { println(r) }
                Nothing => {}
            }

            let c: Shape := Shape.Circle(r: 7)
            match c {
                Circle(Dot) => { println(Dot + 1) }
                Dot => {}
            }
        }
        """)
        try await assertEqualAsync(try await runFiles([library, entry]), "top\nnested\n8\n")

        let ambiguous = ("main.lila", """
        union Shape = | Dot | Circle(r: Int)
        @sideEffects(Pure) fn Dot() -> Int = 42
        fn main() {
            let s: Shape := Shape.Dot
            match s {
                Dot => {
                    let v := Dot()
                    println(v)
                }
                Circle(r) => { println(r) }
            }
        }
        """)
        await assertCompileError([ambiguous]) { err in
            XCTAssertEqual(
                err,
                .ambiguousName(name: "Dot", candidates: ["'Dot'", "variant of 'Shape'"])
            )
        }
    }
}
