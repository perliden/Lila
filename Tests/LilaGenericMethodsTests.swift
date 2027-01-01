import XCTest
import Foundation
@testable import LilaCompiler

final class LilaGenericMethodsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func check(_ source: String) throws {
        try LilaRunner.checkOnly(files: [LilaSourceFile(name: "main.lila", source: source)])
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) {
        do {
            try self.check(source)
            XCTFail("Expected compile error", file: file, line: line)
        } catch let error as LilaCompileError {
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Instance Generic Methods

    func testObjectGenericMethodsInferenceExplicitPartialDefaultsAndPipe() async throws {
        let source = """
        object Box<T> {
            public let value: T
            @effects(Pure) public fn init(value: T) { self.value := value }
            @effects(Pure) public fn pair<A, B>(a: A, b: B) -> Int { return 2 }
            @effects(Pure) public fn first<A, B>(a: A, b: B) -> A { return a }
            @effects(Pure) public fn withDefault<U>(x: Int, y: Optional<U> := None) -> Int {
                if y.isSome() { return 1 }
                return x
            }
            @effects(Pure) public fn makeOpt<U>(x: Int) -> Optional<U> { return None }
            @effects(Pure) public fn ignore<U>(x: U) -> Int { return 7 }
        }
        object Inc {
            public let base: Int
            @effects(Pure) public fn init(base: Int) { self.base := base }
            @effects(Pure) public fn plus<U>(x: Int, extra: U) -> Int { return self.base + x }
        }
        fn main() {
            let b := Box<Int>(value: 4)
            println(b.pair<String, Int>("a", 1))
            println(b.pair<String>("a", 1))
            println(b.first<String, Int>("left", 1))
            println(b.withDefault<Int>(3))
            println(b.withDefault<Int>(3, y: Some<Int>(5)))
            let inferred: Optional<String> := b.makeOpt(9)
            println(inferred.isNone())
            println(5 |> Inc(base: 10).plus<Int>(extra: 99))
            println(b.ignore("unused"))
            println(b.ignore<Int>(5))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "2\n2\nleft\n3\n1\ntrue\n15\n7\n7\n")
    }

    func testMutatingConsumingAndPointerAutoDerefReceivers() async throws {
        let source = """
        object Acc {
            var n: Int := 0
            @effects(Pure) public fn init(n: Int) { self.n := n }
            deinit {}
            @effects(Pure) public fn get<U>(x: U) -> Int { return self.n }
            public mutating fn add<U>(x: U, delta: Int) -> Int {
                self.n := self.n + delta
                return self.n
            }
            public take fn consume<U>(x: U) -> Int { return self.n }
        }
        fn main() {
            var a := Acc(n: 1)
            do {
                let v: view Acc := a
                println(v.get<Int>(0))
            }
            println(a.add<Int>(0, delta: 4))
            do {
                let m: mut Acc := mut a
                println(m.add<Int>(0, delta: 2))
            }
            let sp: single mut ptr Acc := take a
            println(sp.get<String>("x"))
            println(sp.add<Int>(0, delta: 3))
            let b := Acc(n: 9)
            println((take b).consume<Int>(0))
        }
        """
        // `do { ... }` is not LILA syntax; replace with plain blocks in the actual test source.
        let adjusted = source.replacingOccurrences(of: "do {", with: "{")
        let out = try await run(adjusted)
        XCTAssertEqual(out, "1\n5\n7\n7\n10\n9\n")
    }

    func testGenericOwnersCaptureAvoidanceAndExpectedReturnInference() async throws {
        let source = """
        object Wrap<T> {
            public let value: T
            @effects(Pure) public fn init(value: T) { self.value := value }
            @effects(Pure) public fn id<U>(x: U) -> T { return self.value }
            @effects(Pure) public fn transform<U>(f: @effects(Pure) (T) -> U) -> Wrap<U> {
                return Wrap<U>(value: f(self.value))
            }
            @effects(Pure) public fn makeOpt<U>(x: Int) -> Optional<U> { return None }
        }
        @effects(Pure)
        fn mapWrap<T, U>(w: Wrap<T>, f: @effects(Pure) (T) -> U) -> Wrap<U> {
            return w.transform<U>(f)
        }
        @effects(Pure)
        fn readOwner<U>(w: Wrap<U>) -> U {
            return w.id<Int>(0)
        }
        @effects(Pure)
        fn inferredOwner() -> Optional<String> {
            return Wrap<Int>(value: 3).makeOpt(1)
        }
        @effects(Pure)
        fn mainPure() -> String {
            let w := Wrap<Int>(value: 5)
            let mapped := mapWrap<Int, String>(w, fn (x: Int) -> String = "mapped")
            return mapped.value
        }
        fn main() {
            let w := Wrap<String>(value: "owner")
            println(readOwner(w))
            println(mainPure())
            println(inferredOwner().isNone())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "owner\nmapped\ntrue\n")
    }

    func testUnionLocalAndWhereGenericMethods() async throws {
        let source = """
        union Maybe<T> = | Some(value: T) | None {
            public fn map<U>(f: @effects(Pure) (T) -> U) -> Maybe<U> {
                match self {
                    Some(x) => return Some<U>(f(x))
                    None => return None
                }
            }
            public take fn orElse(fallback: T) -> T {
                match self {
                    Some(x) => return x
                    None => return fallback
                }
            }
        }
        local object Holder {
            let b: Maybe<Int>
            public fn init(b: Maybe<Int>) { self.b := b }
            public fn go<U>(f: @effects(Pure) (Int) -> U) -> Maybe<U> {
                return self.b.map<U>(f)
            }
        }
        local object LocalBox<local? T> {
            let v: T
            public fn init(v: T) { self.v := v }
            public fn map<U>(take f: @effects(Pure) (T) -> U) -> U { return f(self.v) }
        }
        object Util {
            @effects(Pure)
            public fn apply<U>(x: U) -> U {
                return idHelper<U>(x)
            } where {
                @effects(Pure) fn idHelper<V>(v: V) -> V { return v }
            }
        }
        fn main() {
            let h := Holder(b: Some<Int>(3))
            let mapped := h.go<String>(fn (x: Int) -> String = "v")
            match mapped {
                Some(s) => println(s)
                None => println("none")
            }
            let empty: Maybe<String> := Maybe<String>.None
            println((take empty).orElse("fallback"))
            let lb := LocalBox<Int>(v: 4)
            println(lb.map<Int>(fn (x: Int) -> Int = x + 1))
            let u := Util()
            println(u.apply<String>("ok"))
        }
        """
        // `Maybe<T>.None` is not a valid constructor syntax; use `None` with expected type.
        let adjusted = source.replacingOccurrences(of: "Maybe<String>.None", with: "None")
        let out = try await run(adjusted)
        XCTAssertEqual(out, "v\nfallback\n5\nok\n")
    }

    func testComptimeMethodParametersAndComptimeControlFlow() async throws {
        let source = """
        object Meta {
            public fn size<U>(x: U) -> Int {
                comptime if reflect.name(U) == "Int64" {
                    return 8
                } else {
                    return 4
                }
            }
            public fn repeat<comptime N: Int>(x: Int) -> Int { return x + N }
            public fn pick<U, comptime N: Int>(x: U) -> Int {
                comptime if N > 0 {
                    comptime if reflect.name(U) == "Int64" {
                        return 1
                    } else {
                        return 2
                    }
                } else {
                    return 3
                }
            }
        }
        fn main() {
            let m := Meta()
            println(m.size<Int>(1))
            println(m.size<String>("a"))
            println(m.repeat<3>(10))
            println(m.pick<Int, 1>(5))
            println(m.pick<String, 1>("a"))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "8\n4\n13\n1\n2\n")
    }

    func testLifetimeAnnotationOnGenericMethod() async throws {
        let source = """
        object Holder {
            var v: Int := 10
            @lifetime(self)
            public fn borrow<U>(x: U) -> view Int { return self.v }
        }
        fn main() {
            var h := Holder()
            let r := h.borrow<String>("unused")
            println(r)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "10\n")
    }

    // MARK: - Static, Adapts, Invocation, Concurrency

    func testStaticGenericMethodsExplicitAndPrebound() async throws {
        let source = """
        object Plain {
            public static fn id<U>(x: U) -> U { return x }
            public static fn pair<U, V>(x: U, y: V) -> U { return x }
        }
        object Box<T> {
            public let value: T
            @effects(Pure) public fn init(value: T) { self.value := value }
            public static fn id<U>(x: U) -> U { return x }
            public static fn useT<U>(x: T, y: U) -> T { return x }
        }
        fn main() {
            println(Plain.id(1))
            println(Plain.id<String>("a"))
            println(Plain.id<Int>(2))
            println(Plain.pair<String, Int>("ok", 4))
            println(Box<Int>.id("x"))
            println(Box<Int>.id<String>("y"))
            println(Box<Int>.useT(5, "z"))
            println(Box<Int>.useT<Bool>(6, true))
            let f: (String) -> String := Box<Int>.id
            println(f("v"))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "1\na\n2\nok\nx\ny\n5\n6\nv\n")
    }

    func testAdaptsGenericMethodsAndInvocation() async throws {
        let source = """
        object Runner {
            var n: Int := 0
            @effects(Pure) public fn init() {}
            @effects(Contained, Adapts)
            public fn run<U, local? F: Callable() -> U>(take f: F) -> U { return f() }
            @effects(Pure) public fn read<U>(x: U) -> Int { return self.n }
            public mutating fn bump<U>(x: U, by: Int) -> Int {
                self.n := self.n + by
                return self.n
            }
            public take fn consume<U>(x: U) -> Int { return self.n }
        }
        @effects(Pure)
        fn pureInvocation() -> Int {
            let r := Runner()
            let f := fn () -> Int = 9
            let job := invocation r.run<Int>(take f)
            return execute(take job)
        }
        fn main() {
            let r := Runner()
            println(r.run<Int>(fn () = 8))
            println(pureInvocation())
            var m := Runner()
            {
                let job := invocation m.bump<Int>(0, by: 3)
                println(execute(take job))
            }
            println(m.read<Int>(0))
            let c := Runner()
            let job := invocation (take c).consume<Int>(0)
            println(execute(take job))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "8\n9\n3\n3\n0\n")
    }

    func testSynchronizedAndIsolatedObjectGenericMethods() async throws {
        let source = """
        synchronized object SyncCounter {
            isolated var n: Int := 0
            public mutating fn add<U>(x: U, delta: Int) -> Int {
                self.n := self.n + delta
                return self.n
            }
            public fn get<U>(x: U) -> Int { return self.n }
        }
        isolated object IsoCell {
            isolated var n: Int := 0
            public fn init(n: Int) { self.n := n }
            isolated mutating fn add<U>(x: U) -> Int {
                self.n := self.n + 1
                return self.n
            }
            public mutating fn bump<U>(x: U) -> Int {
                return self.add<U>(x)
            }
        }
        fn main() {
            var s := SyncCounter()
            println(s.add<Int>(0, delta: 2))
            println(s.get<String>("x"))
            var i := IsoCell(n: 5)
            println(i.bump<Int>(1))
            println(i.bump<String>("x"))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "2\n2\n6\n7\n")
    }

    // MARK: - Reflection, Cache DTOs & Errors

    func testReflectionOnGenericMethodTemplate() async throws {
        let source = """
        object Plain {
            @effects(Pure)
            public fn identity<U>(x: U) -> U { return x }
        }
        object Wrap<T> {
            public let value: T
            @effects(Pure) public fn init(value: T) { self.value := value }
            @effects(Pure)
            public fn id<U>(x: U) -> T { return self.value }
        }
        fn main() {
            comptime {
                let ps := reflect.params(Plain.identity)
                if ps.count() != 1 {
                    compileError("bad param count")
                }
                if ps[0].name() != "x" {
                    compileError("bad param name")
                }
                if reflect.returnType(Plain.identity).name() != "U" {
                    compileError("bad return type")
                }
                let eff := reflect.sideEffects(Plain.identity)
                if eff.count() != 1 {
                    compileError("bad effects")
                }
                if reflect.returnType(Wrap<Int>.id).name() != "Int64" {
                    compileError("bad owner-substituted return type")
                }
            }
            println(Plain().identity<Int>(3))
            println(Wrap<Int>(value: 5).id<String>("x"))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "3\n5\n")
    }

    func testGenericMethodCacheDTORoundTrip() throws {
        let expressions: [LilaExpr] = [
            .genericMethodCall(
                target: .variable("value"),
                method: "map",
                typeArgs: [.int64],
                args: [.init(expr: .int64(1))]
            ),
            .qualifiedGenericCall(
                typeName: "Box",
                typeArgs: [.int64],
                method: "id",
                methodTypeArgs: [.string],
                args: [.init(expr: .string("x"))]
            ),
        ]
        for expr in expressions {
            let dto = expr.toCacheDTO()
            let data = try PropertyListEncoder().encode(dto)
            let decoded = try PropertyListDecoder().decode(LilaCacheLilaExprDTO.self, from: data)
            XCTAssertEqual(decoded.toModel(), expr)
        }
    }

    func testGenericMethodDiagnosticsAndForbiddenForms() async throws {
        assertCompileError("""
        object Util {
            public fn unary(x: Int) -> Int { return x }
        }
        fn main() {
            println(Util().unary<Int>(1))
        }
        """) { error in
            guard case .genericArgumentCountMismatch(let name, let expected, let actual) = error.kind else {
                return XCTFail("Expected genericArgumentCountMismatch, got \(error)")
            }
            XCTAssertEqual(name, "Util.unary")
            XCTAssertEqual(expected, 0)
            XCTAssertEqual(actual, 1)
            XCTAssertNotNil(error.span)
        }

        assertCompileError("""
        object Util {
            public fn apply<U>(x: U) -> U { return x }
        }
        fn main() {
            println(Util().apply<Int, String>(1))
        }
        """) { error in
            guard case .genericArgumentCountMismatch(let name, let expected, let actual) = error.kind else {
                return XCTFail("Expected genericArgumentCountMismatch, got \(error)")
            }
            XCTAssertEqual(name, "Util.apply")
            XCTAssertEqual(expected, 1)
            XCTAssertEqual(actual, 2)
        }

        assertCompileError("""
        object Util {
            public fn pick<U>(x: Int) -> Int { return x }
        }
        fn main() {
            println(Util().pick(1))
        }
        """) { error in
            guard case .cannotInferTypeArgument(let param, let target) = error.kind else {
                return XCTFail("Expected cannotInferTypeArgument, got \(error)")
            }
            XCTAssertEqual(param, "U")
            XCTAssertEqual(target, "Util.pick")
        }

        assertCompileError("""
        object Box<T> {
            public fn shadow<T>(x: T) -> T { return x }
        }
        fn main() {}
        """) { error in
            XCTAssertEqual(error.kind, .duplicateTypeParameter("T"))
        }

        assertCompileError("""
        object Box<T> {
            public fn shadow<Int>(x: Int) -> Int { return x }
        }
        fn main() {}
        """) { error in
            XCTAssertEqual(error.kind, .duplicateTypeParameter("Int"))
        }

        assertParseError("""
        object Bad {
            public fn init<U>(x: U) {}
        }
        """, messageContaining: "'init' cannot declare generic type parameters")

        assertParseError("""
        object Bad {
            deinit<U> {}
        }
        """, messageContaining: "'deinit' cannot declare generic type parameters")

        assertParseError("""
        object Bad {
            public operator +<U>(rhs: U) -> Int { return 0 }
        }
        """, messageContaining: "custom operators cannot declare generic type parameters")

        assertCompileError("""
        object Plain {
            public fn id<U>(x: U) -> U { return x }
        }
        fn main() {
            let f := Plain().id
        }
        """) { error in
            guard case .undefinedMember(let type, let member) = error.kind else {
                return XCTFail("Expected undefinedMember for bound generic method value, got \(error)")
            }
            XCTAssertEqual(type, "Plain")
            XCTAssertEqual(member, "id")
        }

        assertCompileError("""
        synchronized object Counter {
            isolated var n: Int := 0
            public fn get() -> Int { return self.n }
        }
        union Holder = | Some(value: sync mut ptr Counter) | None {
            @lifetime(self)
            public fn bad<U>(x: U) -> view Holder { return self }
        }
        fn main() {}
        """) { error in
            guard case .pointerError(let message) = error.kind else {
                return XCTFail("Expected pointerError for sync-bearing union generic lifetime, got \(error)")
            }
            XCTAssertTrue(message.contains("sync-bearing union"))
        }

        assertCompileError("""
        synchronized object SyncRunner {
            @effects(Contained, Adapts)
            public fn run<F: Callable() -> Int>(f: F) -> Int { return f() }
        }
        fn main() {}
        """) { error in
            guard case .invalidAnnotation = error.kind else {
                return XCTFail("Expected invalidAnnotation for Adapts on synchronized member, got \(error)")
            }
        }

        assertCompileError("""
        object Box<T> {
            public static fn id<U>(x: U) -> U { return x }
        }
        fn main() {
            println(Box<Int>.id<Int, String>(1))
        }
        """) { error in
            guard case .genericArgumentCountMismatch(let name, let expected, let actual) = error.kind else {
                return XCTFail("Expected genericArgumentCountMismatch, got \(error)")
            }
            XCTAssertEqual(name, "Box.id")
            XCTAssertEqual(expected, 1)
            XCTAssertEqual(actual, 2)
        }
    }
}
