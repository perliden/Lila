import XCTest
@testable import LilaCompiler

final class LilaStringFormattingAndFormattableTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureIO(source: source).stdout
    }

    private func check(_ source: String) throws {
        try LilaRunner.checkOnly(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            strictness: .easy
        )
    }

    private func expectCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) {
        do {
            try self.check(source)
            XCTFail("Expected compile error", file: file, line: line)
        } catch let error as LilaCompileError {
            XCTAssertNotNil(error.span, "Expected SourceSpan on compile error: \(error)", file: file, line: line)
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func expectParseError(
        _ source: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            _ = try parseLila(source: source, fileName: "main.lila")
            XCTFail("Expected parse error for:\n\(source)", file: file, line: line)
        } catch let error as LilaParseError {
            XCTAssertTrue(
                error.message.localizedCaseInsensitiveContains(substring),
                "Expected '\(error.message)' to contain '\(substring)'",
                file: file,
                line: line
            )
            XCTAssertNotNil(error.span, "Expected SourceSpan on parse error", file: file, line: line)
        } catch {
            XCTFail("Expected LilaParseError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Syntax, Literals & Dispatch

    func testBasicInterpolationEscapesNestedAndExpressions() async throws {
        let source = """
        object Point {
            public let x: Int
            public let y: Int
            public fn init(x: Int, y: Int) { self.x := x; self.y := y }
        }
        @effects(Pure)
        fn double(x: Int) -> Int = x * 2
        @effects(Pure)
        fn apply(f: @effects(Pure) (Int) -> Int) -> Int = f(5)
        @effects(Pure)
        fn unwrapOr<T>(o: Optional<T>, fallback: T) -> T {
            match o {
                Some(v) => { return v }
                None => { return fallback }
            }
        }
        fn main() {
            let name := "Bob"
            let age := 42
            println(fmt"My name is {name}, I am {age} years old.")
            println(fmt"{{\\"host\\": \\"{name}\\", \\"port\\": {age}}}")
            println(fmt"{{{age}}}")
            println(fmt"{{}}")
            println(fmt"Outer {fmt"inner {age}"}")
            let opt: Optional<String> := None
            println(fmt"Result: {unwrapOr(opt, "none")}")
            println(fmt"{Point(x: 1, y: 2)}")
            println(fmt"{20 |> double()}")
            println(fmt"{apply(@effects(Pure) fn (x: Int) -> Int = x + 1)}")
            println(fmt"{ age :? }")
            println(fmt"plain text")
            let fmt := 3
            println(fmt"{fmt}")
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, """
        My name is Bob, I am 42 years old.
        {"host": "Bob", "port": 42}
        {42}
        {}
        Outer inner 42
        Result: none
        Point(x: 1, y: 2)
        40
        6
        42
        plain text
        3

        """)
    }

    func testLexerRecognizesFmtLiteralPrefix() throws {
        let tokens = try LilaLexer.tokenize(source: #"let x := fmt"hi {name}" + myfmt"no" + fmt "no""#)
        let fmtTokens = tokens.filter {
            if case .interpolatedString = $0.kind { return true }
            return false
        }
        XCTAssertEqual(fmtTokens.count, 1)
        XCTAssertEqual(fmtTokens.first?.lexeme, #"fmt"hi {name}""#)
        // `myfmt` and space-separated `fmt "..."` remain ordinary identifiers/strings.
        XCTAssertTrue(tokens.contains { if case .identifier("myfmt") = $0.kind { return true }; return false })
        XCTAssertTrue(tokens.contains { if case .identifier("fmt") = $0.kind { return true }; return false })
    }

    func testASTVisitorRewriterAndCacheDTOHandleInterpolatedStrings() throws {
        let source = "fn main() { let s := fmt\"a {x + 1} {y:?}\" }"
        let stmts = try parseLila(source: source)
        struct Collector: LilaASTVisitor {
            var names: [String] = []
            mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
                if case .variable(let name) = expr { names.append(name) }
                return true
            }
        }
        var walkVisitor = Collector()
        for stmt in stmts { try walkVisitor.walk(stmt) }
        XCTAssertEqual(walkVisitor.names, ["x", "y"])

        struct Renamer: LilaASTRewriter {
            mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
                if case .variable(let name) = expr { return .variable("new_" + name) }
                return try expr.mapChildren(&self)
            }
        }
        var renamer = Renamer()
        let rewritten = try renamer.rewriteStmts(stmts)
        struct Check: LilaASTVisitor {
            var names: [String] = []
            mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
                if case .variable(let name) = expr { names.append(name) }
                return true
            }
        }
        var checkVisitor = Check()
        for stmt in rewritten { try checkVisitor.walk(stmt) }
        XCTAssertEqual(checkVisitor.names, ["new_x", "new_y"])

        let parsed = try parseLilaWithSpans(source: source, fileName: "main.lila")
        let dto = parsed.statements.map { $0.toCacheDTO() }
        let roundTrip = dto.map { $0.toModel() }
        XCTAssertEqual(roundTrip, parsed.statements)
    }

    func testParseRejectionsForFmtLiterals() {
        expectParseError(#"fn main() { let s := fmt"{}" }"#, containing: "empty interpolation")
        expectParseError(#"fn main() { var x := 1; let s := fmt"{x" }"#, containing: "expected '}'")
        expectParseError(#"fn main() { let s := fmt"a } b" }"#, containing: "unmatched '}'")
        expectParseError(#"fn main() { let s := fmt"\{x}" }"#, containing: "use '{{'")
        expectParseError(#"fn main() { let s := fmt"a"# + "\n" + #"b" }"#, containing: "raw line breaks")
        expectParseError(#"fn main() { let s := fmt"\{x}" }"#, containing: "unknown escape")
        expectParseError(#"fn main() { let x := 1; let s := fmt"{x:.2}" }"#, containing: "unsupported format specifier")
        expectParseError(#"fn main() { let x := 1; let s := fmt"{x: ?}" }"#, containing: "unsupported format specifier")
        expectParseError(#"fn main() { let s := fmt"{let y := 2}" }"#, containing: "keyword 'let'")
        expectParseError(#"fn main() { let p := 1; let s := fmt"{take p}" }"#, containing: "top level")
        expectParseError(#"fn main() { var x := 1; let s := fmt"{mut x}" }"#, containing: "top level")
        expectParseError(#"fn main() { match "x" { fmt"x" => {} _ => {} } }"#, containing: "not allowed in match patterns")
    }

    // MARK: - Formattable & Dispatch

    private static let userTypeFixture = """
    open std.string { toString }
    object User implements Formattable {
        public let name: String
        public fn init(name: String) { self.name := name }
        @effects(Contained)
        public fn format(out: mut StringBuilder) {
            out.append("U:")
            out.append(self.name)
        }
    }
    union Choice implements Formattable = | Num(v: Int) | Word(v: String) {
        @effects(Contained)
        public fn format(out: mut StringBuilder) {
            match self {
                Num(v) => { out.append("Num("); out.append(toString(v)); out.append(")") }
                Word(v) => { out.append("Word("); out.append(v); out.append(")") }
            }
        }
    }
    isolated object Iso implements Formattable {
        public let v: Int
        public fn init(v: Int) { self.v := v }
        @effects(Contained)
        public fn format(out: mut StringBuilder) {
            out.append("I(")
            out.append(std.string.toString(self.v))
            out.append(")")
        }
    }
    synchronized object Counter implements Formattable {
        isolated var n: Int := 0
        public fn init(n: Int) { self.n := n }
        @effects(Contained)
        public fn format(out: mut StringBuilder) {
            out.append("C(")
            out.append(std.string.toString(self.n))
            out.append(")")
        }
    }
    """

    func testFormattableBuiltinsUserTypesPointersAndHelpers() async throws {
        let source = Self.userTypeFixture + "\n" + """
        @effects(Pure, Adapts)
        fn constrained<T: Formattable>(x: T) -> String = fmt"c={x}"
        @effects(Pure, Adapts)
        fn any<T>(x: T) -> String = fmt"g={x}"
        @effects(Pure)
        fn pureInt(x: Int) -> String = fmt"p={x}"
        fn main() {
            let i := 7
            let uf := 2.5
            let b := true
            println(fmt"{i} {uf} {b}")
            println(toString(i))
            println(toString(uf))
            println(toString(b))
            println(toString("str"))
            println(toString<std.string.StringSlice>(std.string.asSlice("slice")))
            println(fmt"{std.string.asSlice("slice")}")
            println(constrained(i))
            println(constrained(User("alice")))
            println(pureInt(9))
            let u := User("bob")
            let vu: view User := u
            println(fmt"v={vu} d={vu:?}")
            var m := User("mut")
            let mv: mut User := mut m
            println(fmt"m={mv}")
            var heap: single mut ptr User := User("heap")
            println(fmt"s={heap}")
            println(fmt"live={heap.name}")
            let frozen: single const ptr User := take heap
            println(fmt"c={frozen}")
            println(fmt"live2={frozen.name}")
            let multi: multiple const ptr User := take frozen
            println(fmt"multi={multi}")
            println(fmt"opt={Optional<Int>.Some(4)}")
            let choice: Choice := Num(12)
            println(fmt"{choice} {choice:?}")
            var iso := Iso(5)
            println(fmt"{iso}")
            let ctr := Counter(8)
            println(fmt"{ctr}")
            println(any(u))
            println(any([1, 2, 3]))
            local object LocalFmt implements Formattable {
                public let v: Int
                public fn init(v: Int) { self.v := v }
                @effects(Contained)
                public fn format(out: mut StringBuilder) { out.append("LF"); out.append(std.string.toString(self.v)) }
            }
            let lf := LocalFmt(6)
            println(fmt"{lf}")
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, """
        7 2.5 true
        7
        2.5
        true
        str
        slice
        slice
        c=7
        c=U:alice
        p=9
        v=U:bob d=User(name: bob)
        m=U:mut
        s=U:heap
        live=heap
        c=U:heap
        live2=heap
        multi=U:heap
        opt=Some(value: 4)
        Num(12) Num(v: 12)
        I(5)
        C(8)
        g=U:bob
        g=[1, 2, 3]
        LF6

        """)
    }

    func testDebugFormatQuotingAndStructuralFallback() async throws {
        let source = Self.userTypeFixture + "\n" + """
        struct Pair { a: Int, b: String }
        newtype Meters = Int
        fn main() {
            let u := User("alice")
            println(fmt"{u}")
            println(fmt"{u:?}")
            let s := "a\\nb\\t\\"c\\\\\\0d"
            println(fmt"{s:?}")
            println(fmt"{s}")
            let ss := std.string.asSlice("hi\\n")
            println(fmt"{ss:?}")
            let pair := Pair(a: 3, b: "hi")
            println(fmt"{pair} {pair:?}")
            let m := Meters(12)
            println(fmt"{m} {m:?}")
            let arr: Array<User> := [User("x"), User("y")]
            println(fmt"{arr}")
            let arrS: Array<String> := ["a", "b"]
            println(fmt"{arrS} {arrS:?}")
        }
        """
        let captured = try await LilaRunner.runAndCaptureIO(source: source)
        XCTAssertEqual(captured.stdout, """
        U:alice
        User(name: alice)
        "a\\nb\\t\\"c\\\\\\0d"
        a
        b\t"c\\\0d
        "hi\\n"
        Pair(a: 3, b: hi) Pair(a: 3, b: hi)
        12 12
        [User(name: x), User(name: y)]
        [a, b] [a, b]

        """)
    }

    func testStdIOAlignmentAndDebugPrintlnStrictlyStructural() async throws {
        let source = Self.userTypeFixture + "\n" + """
        @effects(IO.Console)
        fn logUser(u: User) { println(u) }
        fn main() {
            let u := User("alice")
            println(u)
            std.io.print(u)
            println("")
            std.io.eprintln(u)
            logUser(u)
            Debug.println(u)
        }
        """
        let captured = try await LilaRunner.runAndCaptureIO(source: source)
        XCTAssertEqual(captured.stdout, "U:alice\nU:alice\nU:alice\n")
        XCTAssertEqual(captured.stderr, "U:alice\nUser(name: alice)\n")
    }

    func testSequentialSegmentsBorrowChecksAndTemporaryDrops() async throws {
        let source = """
        struct Res {
            id: Int
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }
        fn makeRes(id: Int) -> Res = Res(id: id)
        fn main() {
            var arr := [10, 20, 30]
            {
                var it := arr.iter()
                println(fmt"{it.next()} {it.next()}")
            }
            {
                var itm := arr.iterMut()
                println(fmt"{itm.next()} {itm.next()}")
            }
            let r := fmt"{makeRes(1)} {makeRes(2)}"
            println("R:" ++ r)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, """
        Some(value: 10) Some(value: 20)
        Some(value: 10) Some(value: 20)
        drop:2
        drop:1
        R:Res(id: 1) Res(id: 2)

        """)
    }

    func testComptimeFormatting() async throws {
        let source = """
        comptime fn makeMsg(x: Int) -> String = fmt"size={x}"
        comptime {
            std.assert.staticAssert(fmt"{1 + 2}" == "3", "fmt comptime")
            std.assert.staticAssert(makeMsg(5) == "size=5", "fmt comptime fn")
        }
        fn main() {
            println(comptime makeMsg(4))
            println(comptime fmt"outer {3}")
            let s := comptime fmt"{{ok}} {2 * 3:?}"
            println(s)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "size=4\nouter 3\n{ok} 6\n")
    }

    func testCBackendParityForFormatting() async throws {
        let source = Self.userTypeFixture + "\n" + """
        fn main() {
            let u := User("alice")
            let s := "a\\nb"
            let arr := [1, 2, 3]
            println(fmt"u={u} d={u:?} q={s:?} arr={arr} n={42}")
            println(fmt"{u}")
            println(std.string.toString(u))
        }
        """
        let vm = try await run(source)
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0, c.stderr)
        XCTAssertEqual(c.stdout, vm)
    }

    // MARK: - Effects, Pure-Read & Conformance Errors

    func testPureAndAdaptsFormatterEffects() async throws {
        let source = """
        @effects(Contained)
        object LocalFormatter implements Formattable {
            public let v: Int
            public fn init(v: Int) { self.v := v }
            @effects(Contained)
            public fn format(out: mut StringBuilder) { out.append("F"); out.append(std.string.toString(self.v)) }
        }
        @effects(Pure, Adapts)
        fn constrained<T: Formattable>(x: T) -> String = fmt"{x}"
        @effects(Pure, Adapts)
        fn any<T>(x: T) -> String = fmt"{x}"
        @effects(Pure)
        fn use() -> String {
            let f := LocalFormatter(3)
            return constrained(f) ++ any(f)
        }
        fn main() { println(use()) }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "F3F3\n")
    }

    func testPureRejectsEffectfulFormatter() {
        let source = """
        object Bad implements Formattable {
            public let v: Int
            public fn init() { self.v := 1 }
            @effects(IO.Console)
            public fn format(out: mut StringBuilder) { println("io") }
        }
        @effects(Pure)
        fn bad(b: Bad) -> String = fmt"{b}"
        fn main() {}
        """
        expectCompileError(source) { error in
            guard case .pureViolation(let reason) = error.kind else {
                return XCTFail("expected pureViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("IO.Console"), reason)
        }
    }

    func testPureReadConditionPermissionsAndRejections() async throws {
        let ok = """
        @effects(Pure)
        fn label(a: Int, b: Int) -> Bool {
            if fmt"{a}:{b}" == "1:2" { return true }
            return false
        }
        fn main() { println(label(1, 2)) }
        """
        let out = try await run(ok)
        XCTAssertEqual(out, "true\n")

        let mutCall = """
        struct S { v: Int }
        @effects(Contained)
        fn bump(s: mut S) -> Int { s.v := s.v + 1; return s.v }
        fn main() {
            var s := S(v: 1)
            if fmt"{bump(s)}" == "1" { println("y") }
        }
        """
        expectCompileError(mutCall) { error in
            guard case .pureReadConditionViolation = error.kind else {
                return XCTFail("expected pureReadConditionViolation, got \(error)")
            }
        }

        let syncCall = """
        synchronized object Counter {
            isolated var n: Int := 0
            public fn init() {}
            public fn get() -> Int = self.n
        }
        fn main() {
            let c := Counter()
            if fmt"{c.get()}" == "0" { println("y") }
        }
        """
        expectCompileError(syncCall) { error in
            guard case .pureReadConditionViolation = error.kind else {
                return XCTFail("expected pureReadConditionViolation, got \(error)")
            }
        }

        let syncFormatter = """
        synchronized object Counter implements Formattable {
            isolated var n: Int := 0
            public fn init() {}
            @effects(Contained)
            public fn format(out: mut StringBuilder) { out.append("c") }
        }
        fn main() {
            let c := Counter()
            if fmt"{c}" == "c" { println("y") }
        }
        """
        expectCompileError(syncFormatter) { error in
            guard case .pureReadConditionViolation = error.kind else {
                return XCTFail("expected pureReadConditionViolation, got \(error)")
            }
        }

        let globalsFormatter = """
        var g: Int := 0
        @banEffects(Outside, Concurrency, Blocking)
        object G implements Formattable {
            public fn init() {}
            @effects(Globals.Write)
            public fn format(out: mut StringBuilder) { g := 1 }
        }
        fn main() {
            let x := G()
            if fmt"{x}" == "" { println("y") }
        }
        """
        expectCompileError(globalsFormatter) { error in
            guard case .pureReadConditionViolation = error.kind else {
                return XCTFail("expected pureReadConditionViolation, got \(error)")
            }
        }
    }

    func testUnformattableDebugAndConformanceRejections() {
        let voidSlot = #"fn main() { let s := fmt"{print(""):?}" }"#
        expectCompileError(voidSlot) { error in
            guard case .typeMismatch(expected: "non-Void value", actual: "Void") = error.kind else {
                return XCTFail("expected Void type mismatch, got \(error)")
            }
        }

        let closureSlot = """
        @effects(Pure, Adapts)
        fn any<T>(x: T) -> String = fmt"{x}"
        @effects(Pure, Adapts)
        fn identity<T>(x: T) -> T = x
        fn main() {
            let c := identity(@effects(Pure) fn () -> Int = 1)
            println(any(c))
        }
        """
        expectCompileError(closureSlot) { error in
            guard case .typeMismatch(expected: "printable value", _) = error.kind else {
                return XCTFail("expected printable value mismatch, got \(error)")
            }
        }

        let debugIsolated = """
        isolated object Iso implements Formattable {
            public fn init() {}
            @effects(Contained)
            public fn format(out: mut StringBuilder) {}
        }
        fn main() { var i := Iso(); println(fmt"{i:?}") }
        """
        expectCompileError(debugIsolated) { error in
            guard case .isolationError = error.kind else {
                return XCTFail("expected isolationError, got \(error)")
            }
        }

        let debugSync = """
        synchronized object C implements Formattable {
            isolated var x: Int := 0
            public fn init() {}
            @effects(Contained)
            public fn format(out: mut StringBuilder) {}
        }
        fn main() { let c := C(); println(fmt"{c:?}") }
        """
        expectCompileError(debugSync) { error in
            guard case .synchronizedObjectError = error.kind else {
                return XCTFail("expected synchronizedObjectError, got \(error)")
            }
        }

        let structConformance = """
        struct S implements Formattable { v: Int }
        fn main() {}
        """
        expectCompileError(structConformance) { error in
            guard case .conformanceViolation(_, let typespec, _) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(typespec.contains("Formattable"), typespec)
        }

        let newtypeConformance = """
        newtype N = Int implements Formattable
        fn main() {}
        """
        expectCompileError(newtypeConformance) { error in
            guard case .conformanceViolation(_, let typespec, _) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(typespec.contains("Formattable"), typespec)
        }
    }

    func testNonCopyableContainsSyncUnionCannotImplementFormattable() {
        let source = """
        synchronized object Counter {
            isolated var n: Int := 0
            public fn init() {}
        }
        struct Leaf { v: Int }
        union U implements Formattable =
            | WithBoth(c: sync const ptr Counter, p: single mut ptr Leaf)
            | Plain
        {
            @effects(Contained)
            public fn format(out: mut StringBuilder) { out.append("u") }
        }
        fn main() {}
        """
        expectCompileError(source) { error in
            guard case .conformanceViolation(_, let typespec, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(typespec.contains("Formattable"), typespec)
            XCTAssertTrue(reason.contains("non-copyable"), reason)
        }
    }

    func testFormattableSynchronizedObjectEmitsSyncRead() {
        let source = """
        synchronized object Counter implements Formattable {
            isolated var n: Int := 0
            public fn init() {}
            @effects(Contained)
            public fn format(out: mut StringBuilder) { out.append("c") }
        }
        @effects(IO.Console)
        fn bad(c: sync mut ptr Counter) { println(c) }
        fn main() {}
        """
        expectCompileError(source) { error in
            guard case .sideEffectNotPermitted(_, let required, _) = error.kind else {
                return XCTFail("expected sideEffectNotPermitted, got \(error)")
            }
            XCTAssertTrue(required.contains("Sync.Read"), required)
        }
    }
}
