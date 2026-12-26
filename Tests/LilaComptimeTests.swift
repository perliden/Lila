import XCTest
@testable import LilaCompiler

final class LilaComptimeTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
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

    // MARK: - Basic Comptime Functions, Expressions & Blocks

    func testComptimeFunctionsExpressionsAndBlocks() async throws {
        let source = """
        comptime fn fact(n: Int) -> Int {
            if n <= 1 {
                return 1
            }
            return n * fact(n - 1)
        }

        comptime fn fib(n: Int) -> Int {
            var a := 0
            var b := 1
            for _ in 0..n - 1 {
                let next := a + b
                a := b
                b := next
            }
            return a
        }

        let topFact: Int := comptime fact(5)
        let globalConst: Int := 7

        struct Pair {
            a: Int
            b: Int
        }

        comptime fn makePair(x: Int) -> Pair {
            return Pair(a: x + globalConst, b: fact(x))
        }

        comptime {
            if topFact != 120 {
                compileError("topFact mismatch")
            }
        }

        fn main() {
            let f6 := comptime fib(6)
            let p := comptime makePair(4)
            comptime {
                let check := comptime fib(5)
                if check != 5 {
                    compileError("inner comptime failed")
                }
            }
            println(topFact)
            println(f6)
            println(p.a)
            println(p.b)
        }
        """
        try await assertEqualAsync(try await run(source), "120\n8\n11\n24\n")
    }

    func testComptimeCanReturnUnionsObjectsAndEvaluateEffectsFreeHelpers() async throws {
        let source = """
        union Opt = | Empty | Value(n: Int)
        object Box {
            public let v: Int
        }

        @sideEffects(Contained)
        fn pureHelper(x: Int) -> Int {
            return x * x
        }

        comptime fn buildOpt(flag: Bool) -> Opt {
            if flag {
                return Value(pureHelper(5))
            }
            return Empty
        }

        comptime fn buildBox(n: Int) -> Box {
            return Box(v: n + 1)
        }

        fn main() {
            let o := comptime buildOpt(true)
            let b := comptime buildBox(41)
            match o {
                Empty => { println(0) }
                Value(v) => { println(v) }
            }
            println(b.v)
        }
        """
        try await assertEqualAsync(try await run(source), "25\n42\n")
    }

    // MARK: - String Comptime Generic Parameters

    func testStringComptimeGenericParameters() async throws {
        let source = """
        struct Tagged<T, comptime Label: String> {
            value: T
        }

        fn formatTagged<comptime Prefix: String>(x: Int) -> String {
            return Prefix ++ ": " ++ reflectStub(x)
        }

        fn reflectStub(n: Int) -> String {
            if n == 10 { return "10" }
            return "other"
        }

        comptime fn tagName<comptime Prefix: String>() -> String {
            return Prefix ++ "_checked"
        }

        fn main() {
            let t1 := Tagged<Int, "user">(value: 10)
            let msg := formatTagged<"item">(t1.value)
            let tn := comptime tagName<"cfg">()
            println(t1.value)
            println(msg)
            println(tn)
        }
        """
        try await assertEqualAsync(try await run(source), "10\nitem: 10\ncfg_checked\n")

        await assertCompileError("""
        fn greet<comptime Tag: String>() -> String { return Tag }
        fn main() {
            println(greet<123>())
        }
        """) { err in
            guard case .invalidComptimeArgument = err.kind else {
                XCTFail("expected invalidComptimeArgument, got \(err)")
                return
            }
        }
    }

    // MARK: - Reflection & Compile-Time Verification

    func testTypeReflectionStructsObjectsUnionsNewtypesAndPrimitives() async throws {
        let source = """
        struct Point {
            x: Int
            y: Float64
        }

        object Account {
            public let id: Int32
            private var balance: Int
            public fn init(id: Int32, balance: Int) {
                self.id := id
                self.balance := balance
            }
        }

        union Expr =
            | Num(v: Int)
            | Pair(left: Int, right: String)
            | Quit

        newtype Meter = Float64

        comptime {
            if reflect.name(Point) != "Point" or not reflect.isStruct(Point) or reflect.isObject(Point) {
                compileError("Point reflection failed")
            }
            if reflect.name(Int) != "Int64" or reflect.kind(Int) != "primitive" {
                compileError("Int reflection failed")
            }
            if reflect.kind(Account) != "object" or not reflect.isObject(Account) {
                compileError("Account kind failed")
            }
            if reflect.kind(Expr) != "union" or not reflect.isUnion(Expr) {
                compileError("Expr kind failed")
            }
            if reflect.kind(Meter) != "newtype" or not reflect.isNewtype(Meter) {
                compileError("Meter kind failed")
            }

            let pf := reflect.fields(Point)
            if pf.count() != 2 or pf.get(0).name() != "x" or pf.get(1).typeName() != "Float64" {
                compileError("Point fields failed")
            }

            let af := reflect.fields(Account)
            if af.count() != 2 or not af.get(0).isPublic() or af.get(0).isMutable() or af.get(0).isIsolated() {
                compileError("Account field 0 flags failed")
            }
            if af.get(1).isPublic() or not af.get(1).isMutable() or af.get(1).isIsolated() {
                compileError("Account field 1 flags failed")
            }

            let ev := reflect.variants(Expr)
            if ev.count() != 3 or ev.get(0).name() != "Num" or ev.get(1).fieldCount() != 2 {
                compileError("Expr variants count failed")
            }
            if ev.get(1).fieldName(1) != "right" or ev.get(1).fieldType(1) != "String" {
                compileError("Expr variant field failed")
            }
        }

        comptime fn describeStructFields() -> String {
            let fs := reflect.fields(Point)
            var out := ""
            for i in 0..fs.count() - 1 {
                let f := fs.get(i)
                if i > 0 {
                    out := out ++ ","
                }
                out := out ++ f.name() ++ ":" ++ f.typeName()
            }
            return out
        }

        fn main() {
            println(comptime describeStructFields())
        }
        """
        try await assertEqualAsync(try await run(source), "x:Int64,y:Float64\n")
    }

    func testFunctionAnnotationAndEffectReflection() async throws {
        let source = """
        @sideEffects(Pure)
        fn calc(a: Int, label: String) -> Bool {
            return a > 0
        }

        @sideEffects(IO.Console, Blocking, Globals)
        fn writeLog(msg: String) {
            println(msg)
        }

        @sideEffects(IO)
        object Worker {
            public let id: Int
        }

        comptime {
            let ps := reflect.params(calc)
            if ps.count() != 2 or ps.get(0).name() != "a" or ps.get(0).typeName() != "Int64" {
                compileError("params 0 mismatch")
            }
            if ps.get(1).name() != "label" or ps.get(1).typeName() != "String" {
                compileError("params 1 mismatch")
            }
            if reflect.returnType(calc).name() != "Bool" {
                compileError("returnType mismatch")
            }
            if not reflect.isPure(calc) or not reflect.hasAnnotation(calc, "sideEffects") {
                compileError("calc purity annotation failed")
            }
            let calcEff := reflect.sideEffects(calc)
            if calcEff.count() != 1 or calcEff[0] != ReflectSideEffect.Pure {
                compileError("calc sideEffects should be [Pure]")
            }

            let logAnns := reflect.annotations(writeLog)
            if logAnns.count() != 1 or logAnns[0] != "sideEffects" {
                compileError("writeLog annotations failed")
            }
            let logEff := reflect.sideEffects(writeLog)
            if logEff.count() != 3 or not reflect.hasSideEffect(writeLog, ReflectSideEffect.IOConsole) or not reflect.hasSideEffect(writeLog, ReflectSideEffect.Blocking) or not reflect.hasSideEffect(writeLog, ReflectSideEffect.Globals) {
                compileError("writeLog effects failed")
            }
            if reflect.getFuncSideEffects(writeLog).count() != 3 {
                compileError("getFuncSideEffects failed")
            }

            let objEff := reflect.getObjSideEffects(Worker)
            if objEff.count() != 1 or objEff[0] != ReflectSideEffect.IO or not reflect.hasSideEffect(Worker, ReflectSideEffect.IO) or not reflect.hasSideEffect(Worker, ReflectSideEffect.IOConsole) {
                compileError("getObjSideEffects hierarchy check failed")
            }
        }

        fn main() {
            println(comptime reflect.returnType(calc).name())
            println(comptime reflect.isPure(calc))
        }
        """
        try await assertEqualAsync(try await run(source), "Bool\ntrue\n")
    }

    func testGenericsWithReflectionAfterMonomorphization() async throws {
        let source = """
        struct Vec2 { x: Float64, y: Float64 }

        fn inspectType<T>(v: T) -> String {
            let n := comptime reflect.name(T)
            return n
        }

        fn countFields<T>(v: T) -> Int {
            return comptime reflect.fields(T).count()
        }

        fn main() {
            let v := Vec2(x: 1.0, y: 2.0)
            println(inspectType(v))
            println(inspectType(42))
            println(countFields(v))
            println(countFields(42))
        }
        """
        try await assertEqualAsync(try await run(source), "Vec2\nInt64\n2\n0\n")
    }

    // MARK: - Compile Error, Limits & Restrictions

    func testCompileErrorTriggersAndDeadBranchDoesNot() async throws {
        let safeDead = """
        comptime {
            if false {
                compileError("should not fire")
            }
        }
        fn main() { println("ok") }
        """
        try await assertEqualAsync(try await run(safeDead), "ok\n")

        await assertCompileError("""
        comptime {
            compileError("custom diagnostic message")
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .comptimeError("custom diagnostic message"))
        }
    }

    func testComptimeStepAndRecursionLimits() async throws {
        await assertCompileError("""
        comptime {
            var i := 0
            while i < 200000 {
                i := i + 1
            }
        }
        fn main() {}
        """) { err in
            guard case .comptimeLimitExceeded = err.kind else {
                XCTFail("expected comptimeLimitExceeded, got \(err)")
                return
            }
        }

        await assertCompileError("""
        comptime fn recurse(n: Int) -> Int {
            return recurse(n + 1)
        }
        fn main() {
            let x := comptime recurse(0)
        }
        """) { err in
            guard case .comptimeLimitExceeded = err.kind else {
                XCTFail("expected comptimeLimitExceeded, got \(err)")
                return
            }
        }
    }

    func testComptimeRestrictionsAndDescriptorEscapeErrors() async throws {
        // print inside comptime is forbidden
        await assertCompileError("""
        comptime {
            println("no io")
        }
        fn main() {}
        """) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }

        // reading mutable global inside comptime is forbidden
        await assertCompileError("""
        var mutableGlobal: Int := 5
        fn main() {
            let x := comptime mutableGlobal
        }
        """) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }

        // calling comptime fn at runtime is forbidden
        await assertCompileError("""
        comptime fn ctOnly() -> Int { return 7 }
        fn main() {
            println(ctOnly())
        }
        """) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }

        // reflect.* outside comptime is forbidden
        await assertCompileError("""
        fn main() {
            let n := reflect.name(Int)
        }
        """) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }

        // reflection descriptor cannot escape comptime expression to runtime
        await assertCompileError("""
        struct Pt { x: Int }
        fn main() {
            let fs := comptime reflect.fields(Pt)
        }
        """) { err in
            guard case .comptimeOnlyTypeUsedAtRuntime = err.kind else {
                XCTFail("expected comptimeOnlyTypeUsedAtRuntime, got \(err)")
                return
            }
        }
    }
}
