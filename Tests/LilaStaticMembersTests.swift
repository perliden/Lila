import XCTest
@testable import LilaCompiler

final class LilaStaticMembersTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    func testStaticFunctionsConstantsAndFirstClassValues() async throws {
        let source = """
        object Port {
            public let value: UInt16
            public static let maxPort: UInt16 := 65535
            public static let http: Port := Port(80)
            public static fn parse(n: UInt16) -> Port {
                return Port(n)
            }
        }
        fn main() {
            let p := 90 |> Port.parse()
            println(Port.parse(80).value)
            println(p.value)
            println(Port.maxPort)
            println(Port.http.value)
            let f := Port.parse
            println(f(81).value)
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "80\n90\n65535\n80\n81\n")
    }

    func testGenericStaticFunctionInference() async throws {
        let source = """
        object Util {
            public static fn id<T>(x: T) -> T {
                return x
            }
        }
        fn main() {
            println(Util.id(42))
            println(Util.id("ok"))
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "42\nok\n")
    }

    func testUnionStaticConstantsAndFunctions() async throws {
        let source = """
        union Color = Red | Green {
            public static let defaultColor: Color := Red
            public static fn make(green: Bool) -> Color {
                if green { return Green }
                return Red
            }
        }
        fn main() {
            match Color.make(true) {
                Red => println("red")
                Green => println("green")
            }
            match Color.defaultColor {
                Red => println("default-red")
                Green => println("default-green")
            }
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "green\ndefault-red\n")
    }

    func testBuiltInNumericConstants() async throws {
        let source = """
        fn main() {
            println(Int.max)
            println(Int.min)
            println(UInt8.max)
            println(Int.bitWidth)
            println(Float.infinity)
            println(Float.nan != Float.nan)
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "9223372036854775807\n-9223372036854775808\n255\n64\ninf\ntrue\n")
    }

    func testStaticMemberAccessRequiresTypeQualification() async {
        let source = """
        object Port {
            public static fn parse(n: Int) -> Int { return n }
        }
        fn main() {
            let p := Port(1)
            println(p.parse(1))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source))
    }

    func testStaticConstantRejectsNonConstantInitializer() async {
        let source = """
        fn runtimeValue() -> Int { return 1 }
        object Bad {
            public static let value: Int := runtimeValue()
        }
        fn main() { println(Bad.value) }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source))
    }

    func testStaticMembersOnGenericOwners() async throws {
        let source = """
        object Box<T> {
            public let value: T
            public static let tag: Int := 7
            public static fn make(x: T) -> Box<T> { return Box<T>(x) }
            public static fn id<U>(x: U) -> U { return x }
            public fn currentTag() -> Int { return Self.tag }
        }
        union Choice<T> = | Some(value: T) | None {
            public static let tag: Int := 9
            public static fn some(x: T) -> Choice<T> { return Some<T>(x) }
        }
        fn main() {
            let a := Box.make(11)
            let b := Box<Int>.make(12)
            println(a.value)
            println(b.value)
            println(Box<Int>.tag)
            println(Box<String>.tag)
            println(Box<Int>.id("ok"))
            let f := Box<Int>.make
            println(f(13).value)
            println(Box<Int>(14).currentTag())
            println(Choice<Int>.tag)
            match Choice<Int>.some(5) {
                Some(x) => println(x)
                None => println(0)
            }
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "11\n12\n7\n7\nok\n13\n7\n9\n5\n")
    }

    func testGenericOwnerConstrainedStaticMembersAndMembers() async throws {
        let source = """
        object NumBox<T: Number> {
            public let value: T
            public static let zero: T := T.zero
            public static let bits: Int := T.bitWidth
            public static fn one() -> T { return T.one }
            public fn selfZero() -> T { return T.zero }
        }
        fn main() {
            println(NumBox<Int>.zero)
            println(NumBox<Float32>.bits)
            println(NumBox<Int>.one())
            println(NumBox<Int>(4).selfZero())
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "0\n32\n1\n0\n")
    }

    func testConstrainedNumericConstants() async throws {
        let source = """
        typespec MyNum = Number
        fn zero<T: Number>() -> T { return T.zero }
        fn one<T: Integer>() -> T { return T.one }
        fn boundsMax<T: Number>() -> T { return T.max }
        fn bits<T: Number>() -> Int { return T.bitWidth }
        fn inf<T: FloatingPoint>() -> T { return T.infinity }
        fn nan<T: FloatingPoint>() -> T { return T.nan }
        fn aliasZero<T: MyNum>() -> T { return T.zero }
        fn floatAndNumber<T: Number & FloatingPoint>() -> T { return T.infinity }
        fn eitherMax<T: SignedInt | FloatingPoint>() -> T { return T.max }
        fn main() {
            println(zero<Int>())
            println(one<UInt16>())
            println(boundsMax<Float>())
            println(bits<Int8>())
            println(inf<Float32>())
            println(nan<Float>() != nan<Float>())
            println(aliasZero<Int>())
            println(floatAndNumber<Float>())
            println(eitherMax<Int>())
        }
        """
        let output = try await run(source)
        XCTAssertEqual(
            output,
            "0\n1\n1.7976931348623157e+308\n8\ninf\ntrue\n0\ninf\n9223372036854775807\n"
        )
    }

    func testConstrainedNumericConstantViolations() async {
        let nonFloat = """
        fn bad<T: Number>() -> T { return T.infinity }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: nonFloat)) { error in
            guard let err = error as? LilaCompileError,
                  case .undefinedMember(let type, let member) = err.kind else {
                return XCTFail("Expected undefinedMember, got \(error)")
            }
            XCTAssertEqual(type, "T")
            XCTAssertEqual(member, "infinity")
        }
        let unconstrained = """
        fn bad<T>() -> T { return T.zero }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unconstrained)) { error in
            guard let err = error as? LilaCompileError,
                  case .undefinedMember(let type, let member) = err.kind else {
                return XCTFail("Expected undefinedMember, got \(error)")
            }
            XCTAssertEqual(type, "T")
            XCTAssertEqual(member, "zero")
        }
    }

    func testTypespecStaticRequirementsAndGenericDispatch() async throws {
        let source = """
        typespec Factory<T> = object {
            static fn make(value: T) -> Self
            static let tag: Int
            fn get() -> T
        }
        typespec PureMaker = object {
            @effects(Pure) static fn create() -> Self
        }
        object Box<U> implements Factory<U> {
            public let value: U
            public static let tag: Int := 5
            public static fn make(n: U) -> Box<U> { return Box<U>(n) }
            public fn get() -> U { return self.value }
        }
        object PureThing implements PureMaker {
            public let value: Int
            @effects(Pure) public static fn create() -> PureThing { return PureThing(11) }
        }
        union Maybe<T> implements Factory<T> = | Some(value: T) | Other(value: T) {
            public static let tag: Int := 8
            public static fn make(n: T) -> Maybe<T> { return Some<T>(n) }
            public fn get() -> T {
                match self {
                    Some(x) => return x
                    Other(x) => return x
                }
            }
        }
        typespec UnionFactory = object {
            static fn build() -> Self
            static let label: Int
            fn code() -> Int
        }
        union Flag implements UnionFactory = | On | Off {
            public static let label: Int := 4
            public static fn build() -> Flag { return On }
            public fn code() -> Int {
                match self {
                    On => return 1
                    Off => return 2
                }
            }
        }
        fn buildFactory<V, F: Factory<V>>(v: V) -> F {
            return F.make(value: v)
        }
        fn tagOf<F: Factory<Int>>() -> Int { return F.tag }
        fn pureCreate<T: PureMaker>() -> T { return T.create() }
        fn makeFlag<T: UnionFactory>() -> T { return T.build() }
        fn flagLabel<T: UnionFactory>() -> Int { return T.label }
        fn flagCode(x: Flag) -> Int { return x.code() }
        fn main() {
            let b: Box<Int> := buildFactory<Int, Box<Int>>(7)
            println(b.get())
            println(tagOf<Box<Int>>())
            println(pureCreate<PureThing>().value)
            let m: Maybe<Int> := buildFactory<Int, Maybe<Int>>(9)
            println(m.get())
            println(tagOf<Maybe<Int>>())
            println(flagCode(makeFlag<Flag>()))
            println(flagLabel<Flag>())
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "7\n5\n11\n9\n8\n1\n4\n")
    }

    func testTypespecStaticRequirementViolations() async {
        let missing = """
        typespec Needs = object {
            static fn make() -> Self
        }
        object Missing implements Needs {
            public let x: Int := 1
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: missing)) { error in
            guard let err = error as? LilaCompileError,
                  case .conformanceViolation(let type, let spec, let reason) = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(error)")
            }
            XCTAssertEqual(type, "Missing")
            XCTAssertEqual(spec, "Needs")
            XCTAssertTrue(reason.contains("static function 'make'"))
        }

        let privateTag = """
        typespec Needs = object {
            static let tag: Int
        }
        object PrivateTag implements Needs {
            private static let tag: Int := 1
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateTag)) { error in
            guard let err = error as? LilaCompileError,
                  case .conformanceViolation(_, _, let reason) = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("must be 'public'"))
        }

        let badEffects = """
        typespec PureMaker = object {
            @effects(Pure) static fn make() -> Self
        }
        object Thing implements PureMaker {
            public static fn make() -> Thing { return Thing() }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: badEffects)) { error in
            guard let err = error as? LilaCompileError,
                  case .conformanceViolation(_, _, let reason) = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("@effects(Pure)"))
        }

        let wrongKind = """
        typespec Needs = object {
            static fn make() -> Self
        }
        object Wrong implements Needs {
            public static let make: Int := 1
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: wrongKind)) { error in
            guard let err = error as? LilaCompileError,
                  case .conformanceViolation(_, _, let reason) = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("static function 'make'"))
        }
    }

    func testTypespecStaticRequirementParserRejections() {
        assertParseError(
            "typespec Bad = object {\n    static var value: Int\n}",
            messageContaining: "static"
        )
        assertParseError(
            "typespec Bad = object {\n    static mutating fn make() -> Self\n}",
            messageContaining: "static"
        )
        assertParseError(
            "typespec Bad = object {\n    static let value: Int := 1\n}",
            messageContaining: "cannot have a value"
        )
    }

    func testStaticConstantSharedStorageAndDeclarationEffects() async throws {
        let source = """
        object Shared {
            public let v: Int
            public fn init(v: Int) {
                println("INIT")
                self.v := v
            }
            public static let instance: Shared := Shared(42)
        }
        @effects(Pure)
        fn get() -> Int {
            return Shared.instance.v
        }
        fn main() {
            println(get())
            println(Shared.instance.v)
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "INIT\n42\n42\n")

        let impureInitializer = """
        object Impure {
            public let v: Int
            @effects(IO.Console) public fn init() {
                println("bad")
                self.v := 1
            }
        }
        @effects(Pure)
        object Holder {
            public static let x: Impure := Impure()
        }
        fn main() { println(Holder.x.v) }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: impureInitializer)) { error in
            guard let err = error as? LilaCompileError,
                  case .pureViolation(let reason) = err.kind else {
                return XCTFail("Expected pureViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("initializer of 'Impure'"))
        }
    }

    func testPrivateStaticVisibilityAndSelfQualification() async throws {
        let source = """
        object Hidden {
            private static let secret: Int := 4
            private static fn fnSecret() -> Int { return 5 }
            public static fn ok() -> Int { return Hidden.secret + Hidden.fnSecret() }
            public static fn okSelf() -> Int { return Self.secret + Self.fnSecret() }
        }
        fn main() {
            println(Hidden.ok())
            println(Hidden.okSelf())
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "9\n9\n")

        let leakConstant = """
        object Hidden {
            private static let secret: Int := 4
        }
        fn main() { println(Hidden.secret) }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: leakConstant)) { error in
            guard let err = error as? LilaCompileError,
                  case .inaccessibleMember(let type, let member) = err.kind else {
                return XCTFail("Expected inaccessibleMember, got \(error)")
            }
            XCTAssertEqual(type, "Hidden")
            XCTAssertEqual(member, "secret")
        }

        let leakFunction = """
        object Hidden {
            private static fn secret() -> Int { return 4 }
        }
        fn main() { println(Hidden.secret()) }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: leakFunction)) { error in
            guard let err = error as? LilaCompileError,
                  case .inaccessibleMember(let type, let member) = err.kind else {
                return XCTFail("Expected inaccessibleMember, got \(error)")
            }
            XCTAssertEqual(type, "Hidden")
            XCTAssertEqual(member, "secret")
        }
    }
}
