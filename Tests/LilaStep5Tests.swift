import XCTest
@testable import LilaCompiler

final class LilaStep5Tests: LilaTestCase {

    // MARK: - 1. Behavioral Typespecs & Explicit Conformance

    func testBehavioralTypespecConformanceSuccessAndFailure() async throws {
        let valid = """
        typespec CounterSpec = object {
            var count: Int32
            fn current() -> Int32
            mutating fn increment(by: Int32)
        }

        object Counter implements CounterSpec {
            public var count: Int32 := 0

            public fn current() -> Int32 {
                return self.count
            }

            public mutating fn increment(by: Int32) {
                self.count := self.count + by
            }
        }

        fn advance<T: CounterSpec>(c: T, step: Int32) -> Int32 {
            var local := c
            local.increment(step)
            return local.current() + local.count
        }

        fn main() {
            let c := Counter(count: 5)
            println(advance(c, 3))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: valid), "16\n")

        // Missing `implements` fails even when structurally identical (no structural duck typing)
        let missingImplements = """
        typespec Greetable = object {
            fn greet() -> String
        }
        object Greeter {
            public fn greet() -> String { return "hi" }
        }
        fn run<T: Greetable>(g: T) -> String { return g.greet() }
        fn main() {
            println(run(Greeter()))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: missingImplements)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "Greeter", constraint: "Greetable", param: "T")
            )
        }

        // Private method fails conformance
        let privateMethod = """
        typespec Spec = object { fn ping() -> Int }
        object Impl implements Spec {
            fn ping() -> Int { return 1 }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateMethod)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "Impl", typespec: "Spec", reason: "method 'ping' must be 'public'")
            )
        }

        // Mutating method cannot satisfy non-mutating requirement
        let mutatingMismatch = """
        typespec Spec = object { fn read() -> Int }
        object Impl implements Spec {
            public mutating fn read() -> Int { return 1 }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mutatingMismatch)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "Impl", typespec: "Spec", reason: "method 'read' cannot be 'mutating'")
            )
        }

        // Immutable `let` field cannot satisfy `var` field requirement
        let immutableField = """
        typespec Spec = object { var value: Int }
        object Impl implements Spec {
            public let value: Int := 1
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: immutableField)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "Impl", typespec: "Spec", reason: "field 'value' must be mutable ('var')")
            )
        }
    }

    // MARK: - 2. Built-in Sealed Numeric Categories

    func testBuiltInNumericCategories() async throws {
        let source = """
        fn addTwo<T: Number>(a: T, b: T) -> T {
            return a + b
        }

        fn sumRange<T: Integer>(start: T, end: T) -> T {
            var acc: T := 0
            for i in start..end {
                acc := acc + i
            }
            return acc
        }

        fn negateVal<T: SignedInt | FloatingPoint>(v: T) -> T {
            return -v
        }

        fn halfFloat<T: FloatingPoint>(v: T) -> T {
            return v / 2.0
        }

        fn main() {
            println(addTwo(Int16(10), Int16(20)))
            println(addTwo(UInt32(100), UInt32(50)))
            println(addTwo(Float32(1.5), Float32(2.5)))
            println(sumRange(Int32(1), Int32(4)))
            println(sumRange(UInt16(1), UInt16(3)))
            println(negateVal(Int32(9)))
            println(negateVal(2.5))
            println(halfFloat(Float32(9.0)))
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "30\n150\n4.0\n10\n6\n-9\n-2.5\n4.5\n")

        // Unsigned int rejected by SignedInt
        let unsignedInSigned = """
        fn f<T: SignedInt>(x: T) -> T { return -x }
        fn main() {
            let u: UInt32 := 5
            println(f(u))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unsignedInSigned)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "UInt32", constraint: "SignedInt", param: "T")
            )
        }

        // String rejected by Number
        let stringInNumber = """
        fn f<T: Number>(x: T) -> T { return x }
        fn main() {
            println(f("nope"))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: stringInNumber)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "String", constraint: "Number", param: "T")
            )
        }

        // Cannot redefine or implement built-in sealed typespecs
        let redefineSpec = """
        typespec Number = String
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: redefineSpec)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInTypespec("Number"))
        }

        let implementBuiltin = """
        object MyNum implements SignedInt {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: implementBuiltin)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .cannotImplementSealedTypespec(typespec: "SignedInt", type: "MyNum")
            )
        }
    }

    // MARK: - 3. Hierarchical Composition (&, |) & Transitive Conformance

    func testCompositionIntersectionUnionAndTransitivity() async throws {
        let source = """
        typespec HasSize = object {
            fn size() -> Int
        }
        typespec HasLabel = object {
            fn label() -> String
        }
        typespec NamedSized = HasSize & HasLabel

        object Packet implements NamedSized {
            public fn size() -> Int { return 64 }
            public fn label() -> String { return "pkt" }
        }

        object Tag implements HasLabel, HasSize {
            public let text: String
            public fn label() -> String { return self.text }
            public fn size() -> Int { return 1 }
        }

        // Diamond composition: Seq1 & Seq2 share HasSize without duplicate error
        typespec HasTag = object { fn tag() -> String }
        typespec Seq1 = HasSize & HasLabel
        typespec Seq2 = HasSize & HasTag
        object Diamond implements Seq1, Seq2 {
            public fn size() -> Int { return 10 }
            public fn label() -> String { return "d" }
            public fn tag() -> String { return "t" }
        }

        // Works with HasSize alone via transitive conformance from NamedSized
        fn getSize<T: HasSize>(x: T) -> Int {
            return x.size()
        }

        // Works with NamedSized via separate conformance to HasSize & HasLabel
        fn describe<T: NamedSized>(x: T) -> String {
            return x.label()
        }

        // Union typespec: accepts either HasLabel or Integer
        typespec LabelOrInt = HasLabel | Integer
        fn acceptEither<T: LabelOrInt>(x: T) -> Bool {
            return true
        }

        fn main() {
            let p := Packet()
            let t := Tag(text: "ok")
            let d := Diamond()
            println(getSize(p))
            println(describe(p))
            println(describe(t))
            println(getSize(d))
            println(describe(d))
            println(acceptEither(p))
            println(acceptEither(42))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "64\npkt\nok\n10\nd\ntrue\ntrue\n")

        // Union typespec cannot be implemented directly
        let directUnionImpl = """
        typespec A = object { fn a() }
        typespec B = object { fn b() }
        typespec AOrB = A | B
        object Impl implements AOrB {
            public fn a() {}
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: directUnionImpl)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotImplementUnionTypespec(typespec: "AOrB"))
        }
    }

    // MARK: - 4. Generics, Inference, Recursion & Declaration-Time Checking

    func testGenericsInferenceRecursionAndDeclarationErrors() async throws {
        let source = """
        fn id<T>(x: T) -> T {
            return x
        }

        fn countdown<T: Integer>(n: T) -> T {
            if n <= 0 {
                return 0
            }
            return n + countdown(n - 1)
        }

        object Box<T> {
            private let secret: T
            public fn init(val: T) {
                self.secret := val
            }
            public fn get() -> T {
                return self.secret
            }
            public fn sameAs(other: Self) -> Bool {
                return self.secret == other.secret
            }
        }

        struct Pair<A, B> {
            first: A
            second: B
        }

        alias IntBox = Box<Int32>
        newtype WrappedIntBox = Box<Int32>

        fn wrapInBox<T>(v: T) -> Box<T> {
            return Box<T>(v)
        }

        fn unwrapTwice<T>(v: T) -> T {
            let b := wrapInBox(v)
            return b.get()
        }

        fn main() {
            let inferred64 := id(42)
            let inferred32: Int32 := id(42)
            let explicit16 := id<Int16>(7)
            let b1: Box<Int32> := Box(10)
            let b2: IntBox := IntBox(10)
            let wb := WrappedIntBox(b1)
            let pair := Pair(first: b1.get(), second: "hello")

            println(inferred64)
            println(inferred32)
            println(explicit16)
            println(countdown(Int32(4)))
            println(b1.sameAs(b2))
            println(Box<Int32>(wb).get())
            println(unwrapTwice("nested"))
            println(pair.first)
            println(pair.second)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "42\n42\n7\n10\ntrue\n10\nnested\n10\nhello\n")

        // Uncalled invalid generic function fails at declaration time
        let uncalledInvalidGeneric = """
        fn bad<T: Number>(a: T, b: T) -> String {
            return a ++ b
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: uncalledInvalidGeneric)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typeMismatch(expected: "String", actual: "T"))
        }

        // Generic recursion limit prevents infinite monomorphization
        let infiniteMono = """
        object Box<T> {
            public let val: T
        }
        fn explode<T>(x: T) {
            let next := Box(val: x)
            explode(next)
        }
        fn main() {
            explode(1)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: infiniteMono)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .genericRecursionLimitExceeded = typedErr.kind else {
                XCTFail("Expected genericRecursionLimitExceeded, got \(err)")
                return
            }
        }

        // Generic main is rejected
        let genericMain = """
        fn main<T>() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: genericMain)) { err in
            XCTAssertEqual(err as? LilaCompileError, .invalidEntryPoint("entry point 'main' cannot be generic"))
        }
    }

    // MARK: - 5. Generic Typespecs & Associated Types

    func testGenericTypespecsAndAssociatedTypes() async throws {
        let source = """
        typespec Container<T> = object {
            fn get(idx: Int) -> T
        }

        typespec Collection = object {
            type Element: Number
            fn first() -> Element
            fn second() -> Element
        }

        object SingleItem<T> implements Container<T> {
            public let value: T
            public fn get(idx: Int) -> T {
                return self.value
            }
        }

        object TwoNums<T: Number> implements Collection {
            type Element = T
            public let a: T
            public let b: T
            public fn first() -> Element { return self.a }
            public fn second() -> Element { return self.b }
        }

        // Infers E from C: Container<E>
        fn fetchFirst<E, C: Container<E>>(c: C) -> E {
            return c.get(0)
        }

        // Uses associated type projection C.Element with Number bound
        fn sumTwo<C: Collection>(c: C) -> C.Element {
            return c.first() + c.second()
        }

        fn main() {
            let item := SingleItem(value: "LILA")
            let nums := TwoNums<Int32>(a: 18, b: 24)
            println(fetchFirst(item))
            println(sumTwo(nums))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "LILA\n42\n")

        // Associated type constraint violation
        let badAssocConstraint = """
        typespec NumCollection = object {
            type Element: Number
            fn first() -> Element
        }
        object BadCollection implements NumCollection {
            type Element = String
            public fn first() -> String { return "x" }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: badAssocConstraint)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .conformanceViolation(let type, let spec, _) = typedErr.kind else {
                XCTFail("Expected conformanceViolation, got \(err)")
                return
            }
            XCTAssertEqual(type, "BadCollection")
            XCTAssertEqual(spec, "NumCollection")
        }
    }

    // MARK: - 6. Operator Requirements & Custom Operators

    func testOperatorRequirementsAndCustomOperators() async throws {
        let source = """
        typespec Addable = object {
            operator +(a: Self, b: Self) -> Self
        }

        typespec Negatable = object {
            operator -(v: Self) -> Self
        }

        object Vec2 implements Addable, Negatable, Equatable {
            private var x: Int32
            private var y: Int32

            public fn init(x: Int32, y: Int32) {
                self.x := x
                self.y := y
            }

            public fn total() -> Int32 {
                return self.x + self.y
            }

            public operator +(a: Self, b: Self) -> Self {
                return Vec2(a.x + b.x, a.y + b.y)
            }

            public operator -(v: Self) -> Self {
                return Vec2(-v.x, -v.y)
            }
        }

        object Meter implements Addable {
            public let value: Int

            public operator +(a: Self, b: Self) -> Self {
                return Meter(value: a.value + b.value)
            }
        }

        fn addAndNegate<T: Addable & Negatable>(a: T, b: T) -> T {
            return -(a + b)
        }

        fn areEqual<T: Equatable>(a: T, b: T) -> Bool {
            return a == b
        }

        fn main() {
            let v := addAndNegate(Vec2(2, 3), Vec2(4, 1))
            println(v.total())
            println(areEqual(Vec2(1, 2), Vec2(1, 2)))
            println(areEqual(Int32(10), Int32(10)))
            let m := Meter(value: 7) + Meter(value: 8)
            println(m.value)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "-10\ntrue\ntrue\n15\n")

        // Object missing unary `-` fails Negatable conformance
        let missingNegOp = """
        typespec Negatable = object {
            operator -(v: Self) -> Self
        }
        object PositiveOnly implements Negatable {
            public let v: Int
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: missingNegOp)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "PositiveOnly", typespec: "Negatable", reason: "missing operator '-'")
            )
        }

        // Object containing a function field cannot satisfy Equatable without custom == / !=
        let fnFieldEquatable = """
        object CallbackBox implements Equatable {
            public let cb: (Int) -> Int
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: fnFieldEquatable)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "CallbackBox", typespec: "Equatable", reason: "missing operator '=='")
            )
        }
    }

    // MARK: - 7. Marker Typespecs, Complete Declarations, Sealed Typespecs & Conflicts

    func testMarkerTypespecsSealedTypespecsAndDuplicateRules() async throws {
        // Marker typespecs are nominal and distinct
        let markerCheck = """
        typespec ThreadSafe
        typespec Serializable
        object SafeObj implements ThreadSafe {}
        fn requireSer<T: Serializable>(x: T) {}
        fn main() {
            requireSer(SafeObj())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: markerCheck)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "SafeObj", constraint: "Serializable", param: "T")
            )
        }

        // Sealed typespec `for` allow-list enforcement
        let sealedSpecReject = """
        sealed typespec Trusted for GoodType = object { fn ok() -> Bool }
        object GoodType implements Trusted {
            public fn ok() -> Bool { return true }
        }
        object BadType implements Trusted {
            public fn ok() -> Bool { return false }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: sealedSpecReject)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .cannotImplementSealedTypespec(typespec: "Trusted", type: "BadType")
            )
        }

        // Inline `implements` on struct and newtype works cleanly
        let inlineStructAndNewtypeOk = """
        typespec Mark
        struct Token implements Mark { val: Int }
        newtype Code = Int implements Mark, Equatable
        fn check<T: Mark>(t: T) -> Bool { return true }
        fn same<T: Equatable>(a: T, b: T) -> Bool { return a == b }
        fn main() {
            println(check(Token(val: 1)))
            println(same(Code(7), Code(7)))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: inlineStructAndNewtypeOk), "true\ntrue\n")

        // Duplicate direct conformance within `implements`
        let directDuplicate = """
        typespec Mark
        object Dup implements Mark, Mark {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: directDuplicate)) { err in
            XCTAssertEqual(err as? LilaCompileError, .duplicateConformance(type: "Dup", typespec: "Mark"))
        }

        // Duplicate transitive conformance (`Sequence` already implies `Container`)
        let transitiveDuplicate = """
        typespec Container = object { fn count() -> Int }
        typespec Iterable = object { fn iter() -> Int }
        typespec Sequence = Container & Iterable
        object List implements Sequence, Container {
            public fn count() -> Int { return 0 }
            public fn iter() -> Int { return 0 }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: transitiveDuplicate)) { err in
            XCTAssertEqual(err as? LilaCompileError, .duplicateConformance(type: "List", typespec: "Container"))
        }

        // Private members remain inaccessible outside their object
        let privateAccessRejected = """
        object SecretBox {
            private var val: Int := 42
        }
        fn main() {
            let b := SecretBox(val: 42)
            println(b.val)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateAccessRejected)) { err in
            XCTAssertEqual(err as? LilaCompileError, .inaccessibleMember(type: "SecretBox", member: "val"))
        }
    }

    // MARK: - 8. Compile-Time-Only Guarantees & REPL Persistence

    func testCompileTimeErasureAndReplPersistence() async throws {
        // Using a typespec as a concrete variable type fails
        let concreteTypespecVar = """
        typespec Printable = object { fn show() -> String }
        fn main() {
            let x: Printable := 1
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: concreteTypespecVar)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typespecUsedAsConcreteType("Printable"))
        }

        // Lowered program has zero compile-time declarations
        let source = """
        typespec NumBoxed = object { fn get() -> Int32 }
        object Box<T> implements NumBoxed {
            public let val: T
            public fn get() -> Int32 { return 5 }
        }
        fn id<T>(x: T) -> T { return x }
        fn main() {
            let a := id(Box<Int32>(val: 1))
            println(a.get())
        }
        """
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgram(parsed)
        for stmt in checked.statements {
            switch stmt {
            case .typespecDecl, .aliasDecl, .aliasTypeDecl, .newtypeDecl:
                XCTFail("Expected compile-time declaration to be erased, found \(stmt)")
            case .funcDecl(_, _, _, _, let tp, _, _, _, _, _):
                XCTAssertTrue(tp.isEmpty)
            case .objectDecl(_, _, _, _, _, _, let tp, _, _, _, _, _, _, let ops, _):
                XCTAssertTrue(tp.isEmpty)
                XCTAssertTrue(ops.isEmpty)
            default:
                break
            }
        }
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "5\n")

        // REPL persistence across lines
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "typespec Named = object { fn name() -> String }",
            session: env
        )
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "object NamedInt implements Named { public let v: Int32; public fn name() -> String { return \"i32\" } }",
            session: env
        )
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "fn labelOf<T: Named>(x: T) -> String { return x.name() }",
            session: env
        )
        let (out, val) = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "labelOf(NamedInt(v: 9))",
            session: env
        )
        XCTAssertEqual(out, "i32\n")
        XCTAssertEqual(val, .string("i32"))
    }

    // MARK: - 9. Audit Fixes & Edge Cases

    func testAuditFixesBareGenericsSelfCapabilitiesAndSealedSpecs() async throws {
        // 1. Bare unparameterized generics rejected (while `sealed typespec ... for Base` still works)
        let bareGeneric = """
        struct Box<T> { val: T }
        fn take(b: Box) {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: bareGeneric)) { err in
            XCTAssertEqual(err as? LilaCompileError, .genericArgumentCountMismatch(name: "Box", expected: 1, actual: 0))
        }

        let sealedForGenericBase = """
        sealed typespec Allowed for Box = object { fn ok() -> Bool }
        object Box<T> implements Allowed {
            public let val: T
            public fn ok() -> Bool { return true }
        }
        fn main() { println(Box<Int>(val: 1).ok()) }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: sealedForGenericBase), "true\n")

        // 2. Associated types inside `.function` types (conformance & generic monomorphization)
        let assocInFunctionType = """
        typespec Container = object {
            type Element
            @sideEffects(IO.Console, Blocking)
            fn forEach(f: @sideEffects(IO.Console, Blocking) (Element) -> Void)
        }
        @sideEffects(IO.Console, Blocking)
        object Pair<T> implements Container {
            type Element = T
            public let a: T
            public let b: T
            @sideEffects(IO.Console, Blocking)
            public fn forEach(f: @sideEffects(IO.Console, Blocking) (T) -> Void) {
                f(self.a)
                f(self.b)
            }
        }
        @sideEffects(IO.Console, Blocking)
        fn applyFirst<C: Container>(c: C, f: @sideEffects(IO.Console, Blocking) (C.Element) -> Void) {
            c.forEach(f)
        }
        @sideEffects(IO.Console, Blocking)
        fn show(n: Int32) { println(n) }
        fn main() {
            applyFirst(Pair<Int32>(a: 3, b: 4), show)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: assocInFunctionType), "3\n4\n")

        // 3. `ensureTypeReady` validates generics nested inside function types
        let invalidNestedInFn = """
        object NumBox<T: Number> { public let v: T }
        fn take(f: (NumBox<String>) -> Void) {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: invalidNestedInFn)) { err in
            XCTAssertEqual(err as? LilaCompileError, .constraintNotSatisfied(type: "String", constraint: "Number", param: "T"))
        }

        // 4. `Self` rejected outside type context and substituted inside `Box<Self>`
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { let x: Self := 1 }")) { err in
            XCTAssertEqual(err as? LilaCompileError, .selfTypeOutsideTypeContext)
        }

        let selfInGenericCall = """
        struct Wrapper<T> { inner: T }
        object Node {
            public let id: Int
            public fn wrapped() -> Wrapper<Self> {
                return Wrapper<Self>(inner: self)
            }
        }
        fn main() {
            let w := Node(id: 77).wrapped()
            println(w.inner.id)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: selfInGenericCall), "77\n")

        // 5. `A & B` intersection preserves mutable fields, associated constraints, and non-mutating overloads
        let intersectionCaps = """
        typespec HasXRead = object { let x: Int }
        typespec HasXWrite = object { var x: Int }
        typespec HasElem = object { type Element; @sideEffects(Contained) fn get() -> Element }
        typespec NumElem = object { type Element: Number }
        typespec PingMut = object { @sideEffects(Contained) mutating fn ping() -> Int }
        typespec PingConst = object { @sideEffects(Contained) fn ping() -> Int }

        @sideEffects(Contained)
        object Item implements HasXRead, HasXWrite, HasElem, NumElem, PingMut, PingConst {
            type Element = Int32
            public var x: Int := 1
            public fn get() -> Int32 { return 5 }
            public fn ping() -> Int { return 9 }
        }

        @sideEffects(IO.Console, Blocking)
        fn tweak<T: HasXRead & HasXWrite & HasElem & NumElem & PingMut & PingConst>(v: T) -> Int {
            var local := v
            local.x := 10
            let n := local.get() + local.get()
            println(n)
            return v.ping() + local.x
        }

        fn main() {
            println(tweak(Item()))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: intersectionCaps), "10\n19\n")

        // 6. `sealed typespec` without `for` rejects purely compositional direct `implements`
        let sealedNoFor = """
        typespec A
        typespec B
        sealed typespec Combo = A & B
        object Impl implements Combo {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: sealedNoFor)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotImplementSealedTypespec(typespec: "Combo", type: "Impl"))
        }

        // 7. Duplicate member in behavioral typespec AST is rejected
        let dupBehavioralAST: [LilaStmt] = [
            .typespecDecl(
                name: "DupSpec",
                isSealed: false,
                typeParams: [],
                permittedTypes: nil,
                body: .behavioral(members: [
                    .method(isMutating: false, name: "f", params: [], returnType: .int64),
                    .method(isMutating: false, name: "f", params: [], returnType: .int64),
                ])
            ),
            .funcDecl(name: "main", params: [], returnType: .void, body: []),
        ]
        XCTAssertThrowsError(try LilaTypeChecker.checkProgram(dupBehavioralAST)) { err in
            XCTAssertEqual(err as? LilaCompileError, .duplicateMember(type: "typespec", member: "f"))
        }
    }

    // MARK: - 10. Complete Type Declarations & Built-In Value Capabilities

    func testCompleteTypeDeclarationsAndBuiltInCapabilities() async throws {
        let builtInCapabilitiesSource = """
        fn checkOrd<T: Comparable>(a: T, b: T) -> Int {
            return a.compare(b)
        }

        fn checkEq<T: Equatable>(a: T, b: T) -> Bool {
            return a == b and not (a != b)
        }

        fn checkHash<T: Hashable>(a: T, b: T) -> Bool {
            return a.hash() == b.hash()
        }

        @sideEffects(Pure)
        fn pureCompareNumber<T: Number>(a: T, b: T) -> Int {
            return a.compare(b)
        }

        fn numberViaOrd<T: Number>(a: T, b: T) -> Int {
            return checkOrd(a, b)
        }

        @sideEffects(Pure)
        fn pureHashSigned<T: SignedInt>(v: T) -> UInt64 {
            return v.hash()
        }

        @sideEffects(Contained)
        object UserId implements Comparable, Hashable {
            public let value: UInt64

            public fn compare(other: UserId) -> Int {
                if self.value < other.value { return -1 }
                if self.value > other.value { return 1 }
                return 0
            }

            public fn hash() -> UInt64 {
                return self.value
            }
        }

        fn main() {
            println(checkOrd(Int16(-5), Int16(3)))
            println(checkOrd(Int32(10), Int32(10)))
            println(checkOrd(Int64(9), Int64(2)))
            println(checkOrd(UInt16(1), UInt16(4)))
            println(checkOrd(UInt32(5), UInt32(5)))
            println(checkOrd(UInt64(8), UInt64(2)))
            println(checkOrd(Float32(1.5), Float32(2.5)))
            println(checkOrd(Float64(3.5), Float64(1.25)))
            println(checkOrd("alpha", "beta"))
            println(checkOrd(false, true))

            println(checkEq(Int32(7), Int32(7)))
            println(checkEq("lila", "lila"))
            println(checkEq(true, true))

            println(checkHash(Int16(4), Int16(4)))
            println(checkHash(UInt32(99), UInt32(99)))
            println(checkHash(Float32(-0.0), Float32(0.0)))
            println(checkHash(-0.0, 0.0))
            println(checkHash("abc", "abc"))
            println(checkHash(false, false))
            println(Int32(12).hash() != Int32(13).hash())

            println(pureCompareNumber(Int32(2), Int32(5)))
            println(numberViaOrd(Float32(3.0), Float32(1.0)))
            println(pureHashSigned(Int32(42)) == Int32(42).hash())

            let u1 := UserId(value: 100)
            let u2 := UserId(value: 200)
            println(checkOrd(u1, u2))
            println(u1.hash())

            let ctOrd := comptime "a".compare("b")
            let ctHashMatch := comptime ("hello".hash() == "hello".hash())
            let ctNegZero := comptime ((-0.0).hash() == (0.0).hash())
            println(ctOrd)
            println(ctHashMatch)
            println(ctNegZero)
        }
        """
        let expectedOutput = [
            "-1", "0", "1", "-1", "0", "1", "-1", "1", "-1", "-1",
            "true", "true", "true",
            "true", "true", "true", "true", "true", "true", "true",
            "-1", "1", "true",
            "-1", "100",
            "-1", "true", "true",
        ].joined(separator: "\n") + "\n"
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: builtInCapabilitiesSource), expectedOutput)

        // Comptime and runtime hashes match identically for built-in values
        let comptimeRuntimeHashSync = """
        fn main() {
            let ct := comptime Int32(42).hash()
            let rt := Int32(42).hash()
            let ctStr := comptime "lila".hash()
            let rtStr := "lila".hash()
            println(ct == rt)
            println(ctStr == rtStr)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: comptimeRuntimeHashSync), "true\ntrue\n")

        // Built-in typespecs Equatable, Comparable, Hashable cannot be redefined
        for specName in ["Equatable", "Comparable", "Hashable"] {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: """
            typespec \(specName)
            fn main() {}
            """)) { err in
                XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInTypespec(specName))
            }
        }

        // User-defined types do not get built-in Comparable or Hashable automatically
        let userMissingComparable = """
        struct Point { x: Int, y: Int }
        fn cmp<T: Comparable>(a: T, b: T) -> Int { return a.compare(b) }
        fn main() {
            println(cmp(Point(1, 2), Point(3, 4)))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: userMissingComparable)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "Point", constraint: "Comparable", param: "T")
            )
        }

        // Newtype does not inherit Comparable/Hashable from its underlying built-in type
        let newtypeNoInheritance = """
        newtype Id = Int implements Comparable
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: newtypeNoInheritance)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "Id", typespec: "Comparable", reason: "missing method 'compare'")
            )
        }
    }

    func testBuiltInShadowingRejectedInVariablesAndComptimeParamsExecute() async throws {
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            let Int := 1
        }
        """)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInType("Int"))
        }

        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            var Number := 2
        }
        """)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInTypespec("Number"))
        }

        let comptimeSource = """
        fn doubleVal(x: Int) -> Int {
            return x * 2
        }

        fn addScaled<comptime Factor: Int, comptime transform: (Int) -> Int>(x: Int) -> Int {
            return transform(x) + Factor
        }

        fn main() {
            println(addScaled<7, doubleVal>(5))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: comptimeSource), "17\n")
    }

    func testLocalNominalDeclarationsInsideGenericFunctionsMonomorphize() async throws {
        let source = """
        @sideEffects(IO.Console, Blocking)
        fn summarizeLocal<T>(item: T, label: String) -> String {
            alias ValueType = T
            struct Box { val: ValueType }
            union MaybeBox =
                | Empty
                | Present(box: Box)
            @sideEffects(Contained)
            object Formatter {
                public let prefix: String
                public fn format(v: ValueType) -> String {
                    let b := Box(val: v)
                    let m := Present(b)
                    match m {
                        Empty => { return self.prefix ++ ": empty" }
                        Present(inner) => { return self.prefix }
                    }
                    return self.prefix
                }
            }
            let fmt := Formatter(prefix: label)
            println(Box(val: item).val)
            return fmt.format(item)
        }

        fn main() {
            println(summarizeLocal(42, "num"))
            println(summarizeLocal("hi", "str"))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "42\nnum\nhi\nstr\n")
    }


    // MARK: - 11. Generic Union Type-Call Newtype Conversion Policy

    func testGenericAliasUnionNewtypeConversionPolicy() async throws {
        let valid = """
        newtype WrappedOpt = Optional<Int>
        alias OptInt = Optional<Int>
        fn main() {
            let w := WrappedOpt(Some(1))
            let x: OptInt := OptInt(w)
            match x {
                Some(v) => println(v)
                None => println(0)
            }
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: valid), "1\n")

        let mutMarker = """
        newtype WrappedOpt = Optional<Int>
        alias OptInt = Optional<Int>
        fn main() {
            let w := WrappedOpt(Some(1))
            let x: OptInt := OptInt(mut w)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mutMarker)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .pointerError("unexpected 'mut' marker in newtype unwrap to 'Optional<Int64>'")
            )
        }

        let takeMarker = """
        newtype WrappedOpt = Optional<Int>
        alias OptInt = Optional<Int>
        fn main() {
            let w := WrappedOpt(Some(1))
            let x: OptInt := OptInt(take w)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: takeMarker)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .pointerError("'take' applies only to non-copyable values, generic type parameters, or mutable 'Optional<T>' places, found copyable type 'WrappedOpt'")
            )
        }

        let isolatedOrigin = """
        struct Data { v: Int }
        newtype SecretOpt = Optional<single mut ptr Data>
        alias OptData = Optional<single mut ptr Data>
        object Holder {
            isolated var secret: SecretOpt
            public fn init() {
                self.secret := SecretOpt(Optional<single mut ptr Data>.Some(Data(v: 1)))
            }
            public fn leak() {
                let leaked := OptData(self.secret)
            }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: isolatedOrigin)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case let .isolationError(msg) = typedErr.kind else {
                XCTFail("Expected isolationError, got: \(err)")
                return
            }
            XCTAssertTrue(msg.contains("cannot be unwrapped from newtype"), "got: \(msg)")
        }
    }
}
