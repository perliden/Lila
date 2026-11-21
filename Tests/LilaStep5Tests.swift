import XCTest
@testable import LilaCompiler

final class LilaStep5Tests: XCTestCase {

    // MARK: - 1. Behavioral Typespecs & Explicit Conformance

    func testBehavioralTypespecConformanceSuccessAndFailure() throws {
        let valid = """
        typespec CounterSpec = object {
            var count: Int32
            func current() -> Int32
            mutating func increment(by: Int32)
        }

        object Counter implements CounterSpec {
            public var count: Int32 := 0

            public func current() -> Int32 {
                return self.count
            }

            public mutating func increment(by: Int32) {
                self.count := self.count + by
            }
        }

        func advance<T: CounterSpec>(c: T, step: Int32) -> Int32 {
            var local := c
            local.increment(step)
            return local.current() + local.count
        }

        func main() {
            let c := Counter(count: 5)
            println(advance(c, 3))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: valid), "16\n")

        // Missing `implements` fails even when structurally identical (no structural duck typing)
        let missingImplements = """
        typespec Greetable = object {
            func greet() -> String
        }
        object Greeter {
            public func greet() -> String { return "hi" }
        }
        func run<T: Greetable>(g: T) -> String { return g.greet() }
        func main() {
            println(run(Greeter()))
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: missingImplements)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "Greeter", constraint: "Greetable", param: "T")
            )
        }

        // Private method fails conformance
        let privateMethod = """
        typespec Spec = object { func ping() -> Int }
        object Impl implements Spec {
            func ping() -> Int { return 1 }
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: privateMethod)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "Impl", typespec: "Spec", reason: "method 'ping' must be 'public'")
            )
        }

        // Mutating method cannot satisfy non-mutating requirement
        let mutatingMismatch = """
        typespec Spec = object { func read() -> Int }
        object Impl implements Spec {
            public mutating func read() -> Int { return 1 }
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: mutatingMismatch)) { err in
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
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: immutableField)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "Impl", typespec: "Spec", reason: "field 'value' must be mutable ('var')")
            )
        }
    }

    // MARK: - 2. Built-in Sealed Numeric Categories

    func testBuiltInNumericCategories() throws {
        let source = """
        func addTwo<T: Number>(a: T, b: T) -> T {
            return a + b
        }

        func sumRange<T: Integer>(start: T, end: T) -> T {
            var acc: T := 0
            for i in start..end {
                acc := acc + i
            }
            return acc
        }

        func negateVal<T: SignedInt | FloatingPoint>(v: T) -> T {
            return -v
        }

        func halfFloat<T: FloatingPoint>(v: T) -> T {
            return v / 2.0
        }

        func main() {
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
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "30\n150\n4.0\n10\n6\n-9\n-2.5\n4.5\n")

        // Unsigned int rejected by SignedInt
        let unsignedInSigned = """
        func f<T: SignedInt>(x: T) -> T { return -x }
        func main() {
            let u: UInt32 := 5
            println(f(u))
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: unsignedInSigned)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "UInt32", constraint: "SignedInt", param: "T")
            )
        }

        // String rejected by Number
        let stringInNumber = """
        func f<T: Number>(x: T) -> T { return x }
        func main() {
            println(f("nope"))
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: stringInNumber)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "String", constraint: "Number", param: "T")
            )
        }

        // Cannot redefine or implement built-in sealed typespecs
        let redefineSpec = """
        typespec Number = String
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: redefineSpec)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInTypespec("Number"))
        }

        let implementBuiltin = """
        object MyNum implements SignedInt {}
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: implementBuiltin)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .cannotImplementSealedTypespec(typespec: "SignedInt", type: "MyNum")
            )
        }
    }

    // MARK: - 3. Hierarchical Composition (&, |) & Transitive Conformance

    func testCompositionIntersectionUnionAndTransitivity() throws {
        let source = """
        typespec HasSize = object {
            func size() -> Int
        }
        typespec HasLabel = object {
            func label() -> String
        }
        typespec NamedSized = HasSize & HasLabel

        object Packet implements NamedSized {
            public func size() -> Int { return 64 }
            public func label() -> String { return "pkt" }
        }

        struct Tag {
            text: String
        }
        extend Tag implements HasLabel, HasSize {
            public func label() -> String { return self.text }
            public func size() -> Int { return 1 }
        }

        // Diamond composition: Seq1 & Seq2 share HasSize without duplicate error
        typespec HasTag = object { func tag() -> String }
        typespec Seq1 = HasSize & HasLabel
        typespec Seq2 = HasSize & HasTag
        object Diamond implements Seq1, Seq2 {
            public func size() -> Int { return 10 }
            public func label() -> String { return "d" }
            public func tag() -> String { return "t" }
        }

        // Works with HasSize alone via transitive conformance from NamedSized
        func getSize<T: HasSize>(x: T) -> Int {
            return x.size()
        }

        // Works with NamedSized via separate conformance to HasSize & HasLabel
        func describe<T: NamedSized>(x: T) -> String {
            return x.label()
        }

        // Union typespec: accepts either HasLabel or Integer
        typespec LabelOrInt = HasLabel | Integer
        func acceptEither<T: LabelOrInt>(x: T) -> Bool {
            return true
        }

        func main() {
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
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "64\npkt\nok\n10\nd\ntrue\ntrue\n")

        // Union typespec cannot be implemented directly
        let directUnionImpl = """
        typespec A = object { func a() }
        typespec B = object { func b() }
        typespec AOrB = A | B
        object Impl implements AOrB {
            public func a() {}
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: directUnionImpl)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotImplementUnionTypespec(typespec: "AOrB"))
        }
    }

    // MARK: - 4. Generics, Inference, Recursion & Declaration-Time Checking

    func testGenericsInferenceRecursionAndDeclarationErrors() throws {
        let source = """
        func id<T>(x: T) -> T {
            return x
        }

        func countdown<T: Integer>(n: T) -> T {
            if n <= 0 {
                return 0
            }
            return n + countdown(n - 1)
        }

        object Box<T> {
            private let secret: T
            public func init(val: T) {
                self.secret := val
            }
            public func get() -> T {
                return self.secret
            }
            public func sameAs(other: Self) -> Bool {
                return self.secret == other.secret
            }
        }

        struct Pair<A, B> {
            first: A
            second: B
        }

        alias IntBox = Box<Int32>
        newtype WrappedIntBox = Box<Int32>

        func wrapInBox<T>(v: T) -> Box<T> {
            return Box<T>(v)
        }

        func unwrapTwice<T>(v: T) -> T {
            let b := wrapInBox(v)
            return b.get()
        }

        func main() {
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
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "42\n42\n7\n10\ntrue\n10\nnested\n10\nhello\n")

        // Uncalled invalid generic function fails at declaration time
        let uncalledInvalidGeneric = """
        func bad<T: Number>(a: T, b: T) -> String {
            return a ++ b
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: uncalledInvalidGeneric)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typeMismatch(expected: "String", actual: "T"))
        }

        // Generic recursion limit prevents infinite monomorphization
        let infiniteMono = """
        object Box<T> {
            public let val: T
        }
        func explode<T>(x: T) {
            let next := Box(val: x)
            explode(next)
        }
        func main() {
            explode(1)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: infiniteMono)) { err in
            guard case .genericRecursionLimitExceeded = err as? LilaCompileError else {
                XCTFail("Expected genericRecursionLimitExceeded, got \(err)")
                return
            }
        }

        // Generic main is rejected
        let genericMain = """
        func main<T>() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: genericMain)) { err in
            XCTAssertEqual(err as? LilaCompileError, .invalidEntryPoint("entry point 'main' cannot be generic"))
        }
    }

    // MARK: - 5. Generic Typespecs & Associated Types

    func testGenericTypespecsAndAssociatedTypes() throws {
        let source = """
        typespec Container<T> = object {
            func get(idx: Int) -> T
        }

        typespec Collection = object {
            type Element: Number
            func first() -> Element
            func second() -> Element
        }

        object SingleItem<T> implements Container<T> {
            public let value: T
            public func get(idx: Int) -> T {
                return self.value
            }
        }

        object TwoNums<T: Number> implements Collection {
            type Element = T
            public let a: T
            public let b: T
            public func first() -> Element { return self.a }
            public func second() -> Element { return self.b }
        }

        // Infers E from C: Container<E>
        func fetchFirst<E, C: Container<E>>(c: C) -> E {
            return c.get(0)
        }

        // Uses associated type projection C.Element with Number bound
        func sumTwo<C: Collection>(c: C) -> C.Element {
            return c.first() + c.second()
        }

        func main() {
            let item := SingleItem(value: "LILA")
            let nums := TwoNums<Int32>(a: 18, b: 24)
            println(fetchFirst(item))
            println(sumTwo(nums))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "LILA\n42\n")

        // Associated type constraint violation
        let badAssocConstraint = """
        typespec NumCollection = object {
            type Element: Number
            func first() -> Element
        }
        object BadCollection implements NumCollection {
            type Element = String
            public func first() -> String { return "x" }
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: badAssocConstraint)) { err in
            guard case .conformanceViolation(let type, let spec, _) = err as? LilaCompileError else {
                XCTFail("Expected conformanceViolation, got \(err)")
                return
            }
            XCTAssertEqual(type, "BadCollection")
            XCTAssertEqual(spec, "NumCollection")
        }
    }

    // MARK: - 6. Operator Requirements & Custom Operators

    func testOperatorRequirementsAndCustomOperators() throws {
        let source = """
        typespec Addable = object {
            operator +(a: Self, b: Self) -> Self
        }

        typespec Negatable = object {
            operator -(v: Self) -> Self
        }

        typespec Equatable = object {
            operator ==(a: Self, b: Self) -> Bool
        }

        object Vec2 implements Addable, Negatable, Equatable {
            private var x: Int32
            private var y: Int32

            public func init(x: Int32, y: Int32) {
                self.x := x
                self.y := y
            }

            public func total() -> Int32 {
                return self.x + self.y
            }

            public operator +(a: Self, b: Self) -> Self {
                return Vec2(a.x + b.x, a.y + b.y)
            }

            public operator -(v: Self) -> Self {
                return Vec2(-v.x, -v.y)
            }
        }

        struct Meter {
            value: Int
        }
        extend Meter implements Addable {
            public operator +(a: Self, b: Self) -> Self {
                return Meter(value: a.value + b.value)
            }
        }

        func addAndNegate<T: Addable & Negatable>(a: T, b: T) -> T {
            return -(a + b)
        }

        func areEqual<T: Equatable>(a: T, b: T) -> Bool {
            return a == b
        }

        extend Int32 implements Addable, Negatable, Equatable

        func main() {
            let v := addAndNegate(Vec2(2, 3), Vec2(4, 1))
            println(v.total())
            println(areEqual(Vec2(1, 2), Vec2(1, 2)))
            println(addAndNegate(Int32(10), Int32(5)))
            let m := Meter(value: 7) + Meter(value: 8)
            println(m.value)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "-10\ntrue\n-15\n15\n")

        // UInt32 cannot implement Negatable (no unary -)
        let unsignedNegatable = """
        typespec Negatable = object {
            operator -(v: Self) -> Self
        }
        extend UInt32 implements Negatable
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: unsignedNegatable)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .conformanceViolation(type: "UInt32", typespec: "Negatable", reason: "missing operator '-'")
            )
        }

        // Cannot redefine built-in operator on built-in type
        let redefineBuiltinOp = """
        typespec Addable = object { operator +(a: Self, b: Self) -> Self }
        extend Int32 implements Addable {
            public operator +(a: Self, b: Self) -> Self { return a }
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: redefineBuiltinOp)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInOperator(type: "Int32", op: "+"))
        }
    }

    // MARK: - 7. Marker Typespecs, External Conformance, Sealed Types & Conflicts

    func testMarkerTypespecsSealedTypesAndConflictRules() throws {
        // Marker typespecs are nominal and distinct
        let markerCheck = """
        typespec ThreadSafe
        typespec Serializable
        object SafeObj implements ThreadSafe {}
        func requireSer<T: Serializable>(x: T) {}
        func main() {
            requireSer(SafeObj())
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: markerCheck)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .constraintNotSatisfied(type: "SafeObj", constraint: "Serializable", param: "T")
            )
        }

        // Sealed object cannot be extended externally
        let extendSealed = """
        typespec Marker
        sealed object Locked {}
        extend Locked implements Marker
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: extendSealed)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotExtendSealedType(type: "Locked"))
        }

        // Sealed typespec `for` allow-list enforcement
        let sealedSpecReject = """
        sealed typespec Trusted for GoodType = object { func ok() -> Bool }
        object GoodType implements Trusted {
            public func ok() -> Bool { return true }
        }
        object BadType implements Trusted {
            public func ok() -> Bool { return false }
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: sealedSpecReject)) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .cannotImplementSealedTypespec(typespec: "Trusted", type: "BadType")
            )
        }

        // Sealed struct and sealed newtype reject external `extend`, while allowing inline `implements`
        let sealedStructOk = """
        typespec Mark
        sealed struct Token implements Mark { val: Int }
        func check<T: Mark>(t: T) -> Bool { return true }
        func main() {
            println(check(Token(val: 1)))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: sealedStructOk), "true\n")

        let sealedNewtypeExtend = """
        typespec Mark
        sealed newtype Code = Int
        extend Code implements Mark
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: sealedNewtypeExtend)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotExtendSealedType(type: "Code"))
        }

        // Inline generic conformance + specialized extend conflict
        let inlinePlusExtendConflict = """
        typespec Mark
        object Box<T> implements Mark { public let v: T }
        extend Box<Int32> implements Mark
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: inlinePlusExtendConflict)) { err in
            guard case .conflictingConformance(let type, let spec, _) = err as? LilaCompileError else {
                XCTFail("Expected conflictingConformance, got \(err)")
                return
            }
            XCTAssertEqual(type, "Box<Int32>")
            XCTAssertEqual(spec, "Mark")
        }

        // Extend cannot access private fields of an object
        let extendPrivateAccess = """
        typespec Reader = object { func read() -> Int }
        object SecretBox {
            private var val: Int := 42
        }
        extend SecretBox implements Reader {
            public func read() -> Int { return self.val }
        }
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: extendPrivateAccess)) { err in
            XCTAssertEqual(err as? LilaCompileError, .inaccessibleMember(type: "SecretBox", member: "val"))
        }

        // Duplicate conformance via alias (`Int` vs `Int64`)
        let aliasDuplicate = """
        typespec Mark
        extend Int implements Mark
        extend Int64 implements Mark
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: aliasDuplicate)) { err in
            XCTAssertEqual(err as? LilaCompileError, .duplicateConformance(type: "Int64", typespec: "Mark"))
        }

        // Duplicate transitive conformance (`Sequence` already implies `Container`)
        let transitiveDuplicate = """
        typespec Container = object { func count() -> Int }
        typespec Iterable = object { func iter() -> Int }
        typespec Sequence = Container & Iterable
        object List implements Sequence {
            public func count() -> Int { return 0 }
            public func iter() -> Int { return 0 }
        }
        extend List implements Container
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: transitiveDuplicate)) { err in
            XCTAssertEqual(err as? LilaCompileError, .duplicateConformance(type: "List", typespec: "Container"))
        }

        // Overlapping conditional conformances rejected
        let overlappingGeneric = """
        typespec Mark
        object Box<T> { public let v: T }
        extend<T: Integer> Box<T> implements Mark
        extend<T: Number> Box<T> implements Mark
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: overlappingGeneric)) { err in
            guard case .conflictingConformance(let type, let spec, _) = err as? LilaCompileError else {
                XCTFail("Expected conflictingConformance, got \(err)")
                return
            }
            XCTAssertEqual(type, "Box<T>")
            XCTAssertEqual(spec, "Mark")
        }

        // Disjoint concrete specializations succeed and dispatch separately
        let disjointSpecializations = """
        typespec Show = object { func show() -> String }
        object Box<T> { public let v: T }
        extend Box<Int32> implements Show {
            public func show() -> String { return "int32" }
        }
        extend Box<String> implements Show {
            public func show() -> String { return self.v }
        }
        func display<T: Show>(x: T) -> String { return x.show() }
        func main() {
            println(display(Box<Int32>(v: 1)))
            println(display(Box<String>(v: "text")))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: disjointSpecializations), "int32\ntext\n")
    }

    // MARK: - 8. Compile-Time-Only Guarantees & REPL Persistence

    func testCompileTimeErasureAndReplPersistence() throws {
        // Using a typespec as a concrete variable type fails
        let concreteTypespecVar = """
        typespec Printable = object { func show() -> String }
        func main() {
            let x: Printable := 1
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: concreteTypespecVar)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typespecUsedAsConcreteType("Printable"))
        }

        // Lowered program has zero compile-time declarations
        let source = """
        typespec NumBoxed = object { func get() -> Int32 }
        object Box<T> implements NumBoxed {
            public let val: T
            public func get() -> Int32 { return 1 }
        }
        func id<T>(x: T) -> T { return x }
        extend Int32 implements NumBoxed {
            public func get() -> Int32 { return self }
        }
        func main() {
            let a := id(Int32(5))
            println(a.get())
        }
        """
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgram(parsed)
        for stmt in checked.statements {
            switch stmt {
            case .typespecDecl, .extendDecl, .aliasDecl, .aliasTypeDecl, .newtypeDecl:
                XCTFail("Expected compile-time declaration to be erased, found \(stmt)")
            case .funcDecl(_, _, _, let tp, _, _, _):
                XCTAssertTrue(tp.isEmpty)
            case .objectDecl(_, _, _, let tp, _, _, _, _, _, let ops):
                XCTAssertTrue(tp.isEmpty)
                XCTAssertTrue(ops.isEmpty)
            default:
                break
            }
        }
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "5\n")

        // REPL persistence across lines
        let env = LilaEnvironment()
        _ = try LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "typespec Named = object { func name() -> String }",
            environment: env
        )
        _ = try LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "extend Int32 implements Named { public func name() -> String { return \"i32\" } }",
            environment: env
        )
        _ = try LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "func labelOf<T: Named>(x: T) -> String { return x.name() }",
            environment: env
        )
        let (out, val) = try LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "labelOf(Int32(9))",
            environment: env
        )
        XCTAssertEqual(out, "i32\n")
        XCTAssertEqual(val, .string("i32"))
    }

    // MARK: - 9. Audit Fixes & Edge Cases

    func testAuditFixesBareGenericsSelfCapabilitiesAndSealedSpecs() throws {
        // 1. Bare unparameterized generics rejected (while `sealed typespec ... for Base` still works)
        let bareGeneric = """
        struct Box<T> { val: T }
        func take(b: Box) {}
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: bareGeneric)) { err in
            XCTAssertEqual(err as? LilaCompileError, .genericArgumentCountMismatch(name: "Box", expected: 1, actual: 0))
        }

        let sealedForGenericBase = """
        sealed typespec Allowed for Box = object { func ok() -> Bool }
        object Box<T> implements Allowed {
            public let val: T
            public func ok() -> Bool { return true }
        }
        func main() { println(Box<Int>(val: 1).ok()) }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: sealedForGenericBase), "true\n")

        // 2. Associated types inside `.function` types (conformance & generic monomorphization)
        let assocInFunctionType = """
        typespec Container = object {
            type Element
            @sideEffects(IO.Console)
            func forEach(f: @sideEffects(IO.Console) (Element) -> Void)
        }
        @sideEffects(IO.Console)
        object Pair<T> implements Container {
            type Element = T
            public let a: T
            public let b: T
            @sideEffects(IO.Console)
            public func forEach(f: @sideEffects(IO.Console) (T) -> Void) {
                f(self.a)
                f(self.b)
            }
        }
        @sideEffects(IO.Console)
        func applyFirst<C: Container>(c: C, f: @sideEffects(IO.Console) (C.Element) -> Void) {
            c.forEach(f)
        }
        @sideEffects(IO.Console)
        func show(n: Int32) { println(n) }
        func main() {
            applyFirst(Pair<Int32>(a: 3, b: 4), show)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: assocInFunctionType), "3\n4\n")

        // 3. `ensureTypeReady` validates generics nested inside function types
        let invalidNestedInFn = """
        object NumBox<T: Number> { public let v: T }
        func take(f: (NumBox<String>) -> Void) {}
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: invalidNestedInFn)) { err in
            XCTAssertEqual(err as? LilaCompileError, .constraintNotSatisfied(type: "String", constraint: "Number", param: "T"))
        }

        // 4. `Self` rejected outside type context and substituted inside `Box<Self>`
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "func main() { let x: Self := 1 }")) { err in
            XCTAssertEqual(err as? LilaCompileError, .selfTypeOutsideTypeContext)
        }

        let selfInGenericCall = """
        struct Wrapper<T> { inner: T }
        object Node {
            public let id: Int
            public func wrapped() -> Wrapper<Self> {
                return Wrapper<Self>(inner: self)
            }
        }
        func main() {
            let w := Node(id: 77).wrapped()
            println(w.inner.id)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: selfInGenericCall), "77\n")

        // 5. `A & B` intersection preserves mutable fields, associated constraints, and non-mutating overloads
        let intersectionCaps = """
        typespec HasXRead = object { let x: Int }
        typespec HasXWrite = object { var x: Int }
        typespec HasElem = object { type Element; func get() -> Element }
        typespec NumElem = object { type Element: Number }
        typespec PingMut = object { mutating func ping() -> Int }
        typespec PingConst = object { func ping() -> Int }

        object Item implements HasXRead, HasXWrite, HasElem, NumElem, PingMut, PingConst {
            type Element = Int32
            public var x: Int := 1
            public func get() -> Int32 { return 5 }
            public func ping() -> Int { return 9 }
        }

        @sideEffects(IO.Console)
        func tweak<T: HasXRead & HasXWrite & HasElem & NumElem & PingMut & PingConst>(v: T) -> Int {
            var local := v
            local.x := 10
            let n := local.get() + local.get()
            println(n)
            return v.ping() + local.x
        }

        func main() {
            println(tweak(Item()))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: intersectionCaps), "10\n19\n")

        // 6. `sealed typespec` without `for` rejects purely compositional direct `implements`
        let sealedNoFor = """
        typespec A
        typespec B
        sealed typespec Combo = A & B
        object Impl implements Combo {}
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: sealedNoFor)) { err in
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

        // 8. `sealed struct` rejects external `extend`
        let extendSealedStruct = """
        typespec Mark
        sealed struct LockedStruct { v: Int }
        extend LockedStruct implements Mark
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: extendSealedStruct)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotExtendSealedType(type: "LockedStruct"))
        }

        // 9. `extend` on function type and unused `extend` type parameter are rejected
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        typespec Mark
        extend (Int) -> Int implements Mark
        func main() {}
        """)) { err in
            XCTAssertTrue(err is LilaCompileError)
        }
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        typespec Mark
        struct Box<T> { v: T }
        extend<U> Box<Int> implements Mark
        func main() {}
        """)) { err in
            XCTAssertTrue(err is LilaCompileError)
        }
    }

    func testBuiltInShadowingRejectedInVariablesAndComptimeParamsExecute() throws {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
            let Int := 1
        }
        """)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInType("Int"))
        }

        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
            var Number := 2
        }
        """)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotRedefineBuiltInTypespec("Number"))
        }

        let comptimeSource = """
        func doubleVal(x: Int) -> Int {
            return x * 2
        }

        func addScaled<comptime Factor: Int, comptime transform: (Int) -> Int>(x: Int) -> Int {
            return transform(x) + Factor
        }

        func main() {
            println(addScaled<7, doubleVal>(5))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: comptimeSource), "17\n")
    }

    func testLocalNominalDeclarationsInsideGenericFunctionsMonomorphize() throws {
        let source = """
        @sideEffects(IO.Console)
        func summarizeLocal<T>(item: T, label: String) -> String {
            alias ValueType = T
            struct Box { val: ValueType }
            union MaybeBox =
                | Empty
                | Present(box: Box)
            object Formatter {
                public let prefix: String
                public func format(v: ValueType) -> String {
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

        func main() {
            println(summarizeLocal(42, "num"))
            println(summarizeLocal("hi", "str"))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "42\nnum\nhi\nstr\n")
    }
}
