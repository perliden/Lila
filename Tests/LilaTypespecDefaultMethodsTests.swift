import XCTest
@testable import LilaCompiler

final class LilaTypespecDefaultMethodsTests: LilaTestCase {

    func testEquatableDefaultNotEqualAndOverride() async throws {
        let source = """
        object P implements Equatable {
            public let x: Int
            public fn init(x: Int) { self.x := x }
            public operator ==(a: P, b: P) -> Bool = a.x == b.x
        }
        object Custom implements Equatable {
            public let x: Int
            public fn init(x: Int) { self.x := x }
            public operator ==(a: Custom, b: Custom) -> Bool = a.x == b.x
            public operator !=(a: Custom, b: Custom) -> Bool = true
        }
        fn differs<T: Equatable>(a: T, b: T) -> Bool = a != b
        struct Pair implements Equatable { x: Int }
        fn main() {
            println(P(1) != P(2))
            println(P(1) != P(1))
            println(differs(P(1), P(2)))
            println(Custom(1) != Custom(1))
            println(Pair(x: 1) != Pair(x: 2))
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "true\nfalse\ntrue\ntrue\ntrue\n")
    }

    func testDefaultMethodsStaticOverrideAndChaining() async throws {
        let source = """
        typespec Chain = object {
            fn base() -> Int
            @effects(Pure) fn a() -> Int = self.b() + 1
            @effects(Pure) fn b() -> Int = self.base() + 1
            static fn parseFlag(text: String) -> Bool
            @effects(Pure) static fn isYes(text: String) -> Bool = Self.parseFlag(text)
        }
        object Impl implements Chain {
            @effects(Pure) public fn base() -> Int = 1
            @effects(Pure) public static fn parseFlag(text: String) -> Bool = text == "y"
        }
        object Over implements Chain {
            @effects(Pure) public fn base() -> Int = 10
            @effects(Pure) public fn b() -> Int = 100
            @effects(Pure) public static fn parseFlag(text: String) -> Bool = false
        }
        @effects(Pure) fn genericA<T: Chain>(x: T) -> Int = x.a()
        fn main() {
            println(Impl().a())
            println(Impl().b())
            println(Over().a())
            println(Over().b())
            println(genericA(Impl()))
            println(Impl.isYes("y"))
            println(Over.isYes("y"))
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "3\n2\n101\n100\n3\ntrue\nfalse\n")
    }

    func testStructUnionNewtypeAndLocalObjectDefaults() async throws {
        let source = """
        typespec HasArea = object {
            var width: Int
            let height: Int
            @effects(Pure) fn area() -> Int = self.width * self.height
            mutating fn grow(by: Int) { self.width := self.width + by }
        }
        struct Rect implements HasArea {
            width: Int
            height: Int
        }
        typespec Labeled = object {
            @effects(Pure) fn label() -> String = "id"
        }
        newtype UserId = UInt64 implements Equatable, Labeled
        typespec ShapeName = object {
            @effects(Pure) fn name() -> String
            @effects(Pure) fn loud() -> String = self.name() ++ "!"
        }
        union Shape implements ShapeName =
            | Circle(r: Int)
            | Square(s: Int) {
            @effects(Pure) public fn name() -> String = "shape"
        }
        fn main() {
            var r := Rect(width: 3, height: 4)
            println(r.area())
            r.grow(2)
            println(r.area())
            let u := UserId(9)
            println(u.label())
            println(u != UserId(10))
            println(Shape.Circle(1).loud())
            local object Local implements Labeled { public fn init() {} }
            println(Local().label())
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "12\n20\nid\ntrue\nshape!\nid\n")
    }

    func testRefinementDiamondAndConflict() async throws {
        let source = """
        typespec Base = object { @effects(Pure) fn label() -> String = "base" }
        typespec Left = Base & object { fn left() -> Int }
        typespec Right = Base & object { fn right() -> Int }
        object Both implements Left, Right {
            public fn left() -> Int = 1
            public fn right() -> Int = 2
        }
        typespec A = object { fn m() -> Int = 1 }
        typespec B = object { fn m() -> Int = 2 }
        typespec Resolved = A & B & object { @effects(Pure) fn m() -> Int = 3 }
        object Good implements Resolved {}
        fn main() {
            println(Both().label())
            println(Good().m())
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "base\n3\n")

        let conflict = """
        typespec A = object { fn m() -> Int = 1 }
        typespec B = object { fn m() -> Int = 2 }
        object Bad implements A, B {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: conflict)) { error in
            guard let err = error as? LilaCompileError else { XCTFail("expected compile error"); return }
            guard case .conflictingConformance(let type, let spec, let reason) = err.kind else {
                XCTFail("unexpected error: \(err.description)")
                return
            }
            XCTAssertEqual(type, "Bad")
            XCTAssertEqual(spec, "A, B")
            XCTAssertTrue(reason.contains("conflicting default implementations"))
        }
    }

    func testUnannotatedDefaultEffectsSpecializationAndContracts() async throws {
        let source = """
        typespec Loggable = object {
            fn emit() -> Int
            fn work() -> Int = self.emit() + 1
        }
        object PureImpl implements Loggable { @effects(Pure) public fn emit() -> Int = 2 }
        object IoImpl implements Loggable {
            @effects(IO.Console) public fn emit() -> Int { println("emit"); return 3 }
        }
        @effects(Pure) fn pureUse(i: PureImpl) -> Int = i.work()
        @effects(IO.Console) fn ioUse(i: IoImpl) -> Int = i.work()
        fn main() {
            println(pureUse(PureImpl()))
            println(ioUse(IoImpl()))
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "3\nemit\n4\n")

        let pureViolation = """
        typespec Loggable = object {
            fn emit() -> Int
            fn work() -> Int = self.emit() + 1
        }
        object IoImpl implements Loggable {
            @effects(IO.Console) public fn emit() -> Int { println("emit"); return 3 }
        }
        @effects(Pure) fn bad(i: IoImpl) -> Int = i.work()
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: pureViolation)) { error in
            guard let err = error as? LilaCompileError else { XCTFail("expected compile error"); return }
            guard case .pureViolation = err.kind else { XCTFail("unexpected error: \(err.description)"); return }
        }

        let contractViolation = """
        typespec S = object {
            fn req() -> Int
            @effects(Pure) fn m() -> Int = self.req()
        }
        object Impl implements S {
            @effects(IO.Console) public fn req() -> Int { println("x"); return 1 }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: contractViolation)) { error in
            guard let err = error as? LilaCompileError else { XCTFail("expected compile error"); return }
            guard case .pureViolation = err.kind else { XCTFail("unexpected error: \(err.description)"); return }
        }
    }

    func testSynchronizedDefaultWrapperAndTakeRestriction() async throws {
        let source = """
        typespec Readable = object {
            @effects(Contained) fn get() -> Int
            @effects(Contained) fn doubled() -> Int = self.get() * 2
        }
        synchronized object Box implements Readable {
            var v: Int
            public fn init(v: Int) { self.v := v }
            @effects(Contained) public fn get() -> Int = self.v
        }
        fn main() {
            let b := Box(4)
            println(b.doubled())
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "8\n")

        let forbidden = """
        typespec Drain = object {
            @effects(Contained) take fn consume() -> Int
            take fn drain() -> Int = (take self).consume()
        }
        synchronized object Box implements Drain {
            public fn init() {}
            @effects(Contained) public take fn consume() -> Int = 1
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: forbidden)) { error in
            guard let err = error as? LilaCompileError else { XCTFail("expected compile error"); return }
            guard case .conformanceViolation(let type, let spec, let reason) = err.kind else {
                XCTFail("unexpected error: \(err.description)")
                return
            }
            XCTAssertEqual(type, "Box")
            XCTAssertEqual(spec, "Drain")
            XCTAssertTrue(reason.contains("consuming"))
        }
    }

    func testReflectionAndComptimeInheritedDefaults() async throws {
        let source = """
        typespec S = object {
            @effects(Pure) fn m(a: Int) -> Int = a + 1
        }
        object Impl implements S {}
        object Explicit {
            @effects(Pure) public fn n(a: Int) -> Int = a + 1
        }
        @effects(Pure)
        fn verify() {
            comptime {
                let eff := reflect.sideEffects(Impl.m)
                if eff.count() != 1 or eff[0] != ReflectSideEffect.Pure { compileError("eff") }
                let ps := reflect.params(Impl.m)
                if ps.count() != 1 or ps[0].name() != "a" { compileError("params") }
                if reflect.returnType(Impl.m).name() != "Int64" { compileError("return") }
                let explicitParams := reflect.params(Explicit.n)
                if explicitParams.count() != 1 or explicitParams[0].name() != "a" { compileError("explicit params") }
                let explicitEff := reflect.sideEffects(Explicit.n)
                if explicitEff.count() != 1 or explicitEff[0] != ReflectSideEffect.Pure { compileError("explicit eff") }
            }
        }
        fn main() {
            verify()
            let x := comptime Impl().m(4)
            println(x)
            println(Impl().m(5))
            println(Explicit().n(5))
        }
        """
        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "5\n6\n6\n")
    }

    func testCrossModuleDefaultWithPrivateHelper() async throws {
        let spec = LilaSourceFile(name: "specs.lila", source: """
        module Specs
        @effects(Pure) private fn helper() -> Int = 7
        public typespec HasDefault = object {
            @effects(Pure) fn value() -> Int = helper()
        }
        """)
        let entry = LilaSourceFile(name: "entry.lila", source: """
        open Specs
        object Impl implements HasDefault {}
        fn main() { println(Impl().value()) }
        """)
        let out = try await LilaRunner.runAndCaptureOutput(files: [spec, entry])
        XCTAssertEqual(out, "7\n")
    }

    func testCBackendParityForInheritedDefaults() async throws {
        let source = """
        typespec S = object {
            fn base() -> Int
            @effects(Pure) fn m() -> Int = self.base() + 1
        }
        object Impl implements S { @effects(Pure) public fn base() -> Int = 41 }
        struct R implements Equatable { x: Int }
        fn main() {
            println(Impl().m())
            println(R(x: 1) != R(x: 2))
        }
        """
        let vm = try await LilaRunner.runAndCaptureIO(source: source)
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0, c.stderr)
        XCTAssertEqual(c.stdout, vm.stdout)
        XCTAssertEqual(c.stdout, "42\ntrue\n")
    }

    func testForbiddenV1Forms() async throws {
        let defaultParam = """
        typespec S = object { fn m(x: Int := 1) }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: defaultParam)) { error in
            XCTAssertTrue(error is LilaParseError || error is LilaCompileError)
        }

        let whereClause = """
        typespec S = object { fn m() -> Int = 1 where { fn h() -> Int = 1 } }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: whereClause)) { error in
            XCTAssertTrue(error is LilaParseError)
        }

        let undeclaredField = """
        typespec S = object { @effects(Pure) fn m() -> Int = self.missing }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: undeclaredField)) { error in
            guard let err = error as? LilaCompileError else { XCTFail("expected compile error"); return }
            guard case .undefinedMember(let type, let member) = err.kind else {
                XCTFail("unexpected error: \(err.description)")
                return
            }
            XCTAssertEqual(type, "__LilaDefaultSelf")
            XCTAssertEqual(member, "missing")
        }
    }
}
