import XCTest
@testable import LilaCompiler

final class LilaGenericTypespecMethodsTests: LilaTestCase {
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
            XCTAssertNotNil(error.span, file: file, line: line)
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertParseError(
        _ source: String,
        messageContaining expected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        do {
            try self.check(source)
            XCTFail("Expected parse error", file: file, line: line)
        } catch let error as LilaParseError {
            XCTAssertTrue(
                error.message.contains(expected),
                "Expected '\(expected)' in '\(error.message)'",
                file: file,
                line: line
            )
            XCTAssertNotNil(error.span, file: file, line: line)
        }
    }

    private func assertMatchesVM(_ source: String, expectedOutput: String) async throws {
        let vm = try await LilaRunner.runAndCaptureIO(source: source)
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0, c.stderr)
        XCTAssertEqual(c.stdout, vm.stdout)
        XCTAssertEqual(c.stdout, expectedOutput)
    }

    // MARK: - Pipeline & Dispatch

    func testGenericTypespecPipelineVMAndCParity() async throws {
        let source = """
        typespec Sink<In> = object {
            @effects(Contained)
            mutating fn accept(take item: In) -> Bool
        }
        typespec Step<In, Out> = object {
            @effects(Contained)
            fn push<Down: Sink<Out>>(take item: In, down: mut Down) -> Bool
        }
        object FoldSink implements Sink<Int> {
            public var sum: Int := 0
            @effects(Contained)
            public mutating fn accept(item: Int) -> Bool {
                self.sum := self.sum + item
                return self.sum < 1000
            }
        }
        object DoublingSink implements Sink<Int> {
            public var inner: FoldSink
            @effects(Pure)
            public fn init(inner: FoldSink) { self.inner := inner }
            @effects(Contained)
            public mutating fn accept(item: Int) -> Bool {
                return self.inner.accept(item * 2)
            }
        }
        object MapStep implements Step<Int, Int> {
            public fn init() {}
            @effects(Contained)
            public fn push<Down: Sink<Int>>(item: Int, down: mut Down) -> Bool {
                return down.accept(item + 1)
            }
        }
        object FilterMapStep implements Step<Int, Int> {
            public fn init() {}
            @effects(Contained)
            public fn push<Down: Sink<Int>>(item: Int, down: mut Down) -> Bool {
                if item <= 0 { return true }
                return down.accept(item * 10)
            }
        }
        @effects(Contained, Adapts)
        fn forwardOne<In, Out, S: Step<In, Out>, D: Sink<Out>>(
            s: S,
            take item: In,
            down: mut D
        ) -> Bool {
            return s.push(take item, mut down)
        }
        fn main() {
            let step := MapStep()
            var fold := FoldSink()
            let ok := forwardOne<Int, Int, MapStep, FoldSink>(step, 41, mut fold)
            println(ok)
            println(fold.sum)

            let filter := FilterMapStep()
            var fold2 := FoldSink()
            let ok2 := forwardOne<Int, Int, FilterMapStep, FoldSink>(filter, 3, mut fold2)
            println(ok2)
            println(fold2.sum)

            var doubled := DoublingSink(inner: FoldSink())
            let ok3 := forwardOne<Int, Int, MapStep, DoublingSink>(step, 4, mut doubled)
            println(ok3)
            println(doubled.inner.sum)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "true\n42\ntrue\n30\ntrue\n10\n")
    }

    func testComptimeMethodRequirementAndComptimeControlFlow() async throws {
        let source = """
        typespec Sized = object {
            fn size<U: Formattable>() -> Int
        }
        object Schema implements Sized {
            public fn init() {}
            public fn size<V: Formattable>() -> Int {
                comptime if reflect.name(V) == "Int64" {
                    return 8
                } else {
                    return 4
                }
            }
        }
        typespec Source = object {
            fn drain<comptime N: Int>(x: Int) -> Int
        }
        object Drainer implements Source {
            public fn init() {}
            public fn drain<comptime M: Int>(x: Int) -> Int { return x + M }
        }
        fn measure<S: Sized>(s: S) -> Int = s.size<Int>()
        fn drainOne<S: Source>(s: S) -> Int = s.drain<3>(10)
        fn main() {
            let schema := Schema()
            let drainer := Drainer()
            println(measure<Schema>(schema))
            println(schema.size<String>())
            println(drainOne<Drainer>(drainer))
            println(drainer.drain<4>(1))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "8\n4\n13\n5\n")
    }

    func testGenericStaticRequirementExplicitAndInferred() async throws {
        let source = """
        typespec Factory = object {
            static fn build<T: Formattable>(value: T) -> Self
        }
        object Box implements Factory {
            public let v: String
            public fn init(v: String) { self.v := v }
            public static fn build<U: Formattable>(value: U) -> Box {
                return Box(v: "ok")
            }
        }
        fn makeExplicit<F: Factory>(x: String) -> F {
            return F.build<String>(x)
        }
        fn makeInferred<F: Factory>(x: String) -> F {
            return F.build(x)
        }
        fn main() {
            let a := makeExplicit<Box>("hi")
            let b := makeInferred<Box>("yo")
            println(a.v)
            println(b.v)
            println(Box.build("direct").v)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "ok\nok\nok\n")
    }

    // MARK: - Conformance, Bounds & Composition

    func testAlphaBoundsSelfAssocLabelsPipeAndComposition() async throws {
        let source = """
        typespec Sink<In> = object {
            fn accept(item: In) -> Bool
        }
        typespec Step<In, Out> = object {
            fn push<Down: Sink<Out>>(value: In, down: mut Down) -> Bool
        }
        typespec B1 = object {
            @effects(Pure)
            fn map<U: Formattable & Equatable>(value: U) -> Int
        }
        typespec B2 = object {
            @effects(Pure)
            fn map<V: Equatable & Formattable>(x: V) -> Int
        }
        typespec B12 = B1 & B2
        typespec Alt = B1 | B2
        object Impl implements B1, B2 {
            public fn init() {}
            @effects(Pure)
            public fn map<Z: Equatable & Formattable>(y: Z) -> Int { return 1 }
        }
        typespec BoxSpec = object {
            type Elem
            fn put<T: Equatable>(x: T) -> Self.Elem
        }
        object Holder implements BoxSpec {
            type Elem = Int
            public fn init() {}
            public fn put<U: Equatable>(x: U) -> Int { return 7 }
        }
        object KeepSink implements Sink<Int> {
            public fn init() {}
            public fn accept(item: Int) -> Bool = true
        }
        object IdentityStep implements Step<Int, Int> {
            public fn init() {}
            public fn push<D: Sink<Int>>(value: Int, down: mut D) -> Bool {
                return down.accept(value)
            }
        }
        @effects(Pure)
        fn useAB<X: B12>(x: X) -> Int = x.map<String>(value: "hi")
        @effects(Pure)
        fn useAlt<X: Alt>(x: X) -> Int = x.map<String>(value: "hi")
        @effects(Pure)
        fn piped<X: B1>(x: X) -> Int = "hi" |> x.map<String>()
        fn putOne<H: BoxSpec>(h: H) -> H.Elem { return h.put<String>("a") }
        fn connect<T, S: Sink<T>>(s: mut S, x: T) -> Bool { return s.accept(x) }
        fn relay<T, S: Step<T, T>, D: Sink<T>>(s: S, x: T, d: mut D) -> Bool {
            return s.push<D>(x, mut d)
        }
        fn main() {
            let impl := Impl()
            println(useAB<Impl>(impl))
            println(useAlt<Impl>(impl))
            println(piped<Impl>(impl))
            let holder := Holder()
            println(putOne<Holder>(holder))
            var sink := KeepSink()
            println(connect<Int, KeepSink>(mut sink, 3))
            let step := IdentityStep()
            println(relay<Int, IdentityStep, KeepSink>(step, 4, mut sink))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "1\n1\n1\n7\ntrue\ntrue\n")
    }

    func testSealedLocalAndPartialLeadingGenericRequirementDispatch() async throws {
        let source = """
        sealed typespec LocalVisitor for LocalBox = object {
            fn visit<local? T>(value: T) -> Int
        }
        object LocalBox implements LocalVisitor {
            public fn init() {}
            public fn visit<local? U>(item: U) -> Int = 1
        }
        typespec PairSpec = object {
            fn make<A, B: Formattable>(x: A, y: B) -> Int
        }
        object PairImpl implements PairSpec {
            public fn init() {}
            public fn make<X, Y: Formattable>(x: X, y: Y) -> Int = 2
        }
        fn visitOne<V: LocalVisitor>(v: V) -> Int = v.visit<String>("x")
        fn partialMake<P: PairSpec>(p: P) -> Int = p.make<Int>(1, "hi")
        fn main() {
            let v := LocalBox()
            let p := PairImpl()
            println(visitOne<LocalBox>(v))
            println(partialMake<PairImpl>(p))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "1\n2\n")
    }

    func testGenericDefaultsInstanceStaticAndCParity() async throws {
        let source = """
        typespec GenDef = object {
            @effects(Pure)
            fn inc<U>(x: Int) -> Int
            @effects(Pure)
            fn incTwice<U>(x: Int) -> Int = self.inc<U>(x) + 1
            static fn twice<U>(x: Int) -> Int = x * 2
        }
        typespec GenericDef<X> = object {
            @effects(Pure)
            fn tag<U>(x: Int) -> Int = x + 1
        }
        object GImpl implements GenericDef<String> {}
        object GD implements GenDef {
            @effects(Pure)
            public fn init() {}
            @effects(Pure)
            public fn inc<V>(x: Int) -> Int = x + 1
        }
        fn use<G: GenDef>(g: G) -> Int {
            return g.incTwice<String>(5)
        }
        fn useStatic<G: GenDef>() -> Int {
            return G.twice<String>(21)
        }
        fn main() {
            comptime {
                let ps := reflect.params(GD.incTwice)
                if ps.count() != 1 or ps[0].name() != "x" {
                    compileError("bad generic default params")
                }
            }
            let g := GD()
            println(g.incTwice<Int>(5))
            println(use<GD>(g))
            println(useStatic<GD>())
            let gi := GImpl()
            println(gi.tag<Int>(5))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "7\n7\n42\n6\n")
    }

    func testGenericDefaultOnSynchronizedObject() async throws {
        let source = """
        typespec S = object {
            fn f<T>(x: Int) -> Int = x + 5
        }
        synchronized object Sync implements S {
            isolated var n: Int := 0
            public fn init() {}
        }
        fn main() {
            let s := Sync()
            println(s.f<Int>(1))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "6\n")
    }

    func testGenericMethodModesMutatingTakeAndStaticConformance() async throws {
        let source = """
        typespec MutSpec = object {
            mutating fn bump<U>(x: U) -> Int
        }
        object NonMut implements MutSpec {
            public fn init() {}
            public fn bump<V>(x: V) -> Int = 2
        }
        typespec TakeSpec = object {
            take fn consume<U>(x: U) -> Int
        }
        object Consumer implements TakeSpec {
            public fn init() {}
            public take fn consume<V>(x: V) -> Int = 3
        }
        fn main() {
            let nm := NonMut()
            println(nm.bump<Int>(1))
            let c := Consumer()
            println((take c).consume<Int>(1))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "2\n3\n")
    }

    // MARK: - Invocation & Adapts

    func testConstrainedGenericMethodInvocation() async throws {
        let source = """
        typespec Sink<In> = object {
            @effects(Contained)
            mutating fn accept(item: In) -> Bool
        }
        typespec Step<In, Out> = object {
            @effects(Contained)
            fn push<Down: Sink<Out>>(value: In, down: mut Down) -> Bool
        }
        object CollectSink implements Sink<Int> {
            public var sum: Int := 0
            @effects(Contained)
            public mutating fn accept(x: Int) -> Bool {
                self.sum := self.sum + x
                return true
            }
        }
        object IncStep implements Step<Int, Int> {
            @effects(Contained)
            public fn push<D: Sink<Int>>(y: Int, sink: mut D) -> Bool {
                return sink.accept(item: y + 1)
            }
        }
        @effects(Contained, Adapts)
        fn runStep<In, Out, S: Step<In, Out>, D: Sink<Out>>(
            s: S,
            item: In,
            down: mut D
        ) -> Bool {
            let job := invocation s.push<D>(value: item, down: mut down)
            return execute(take job)
        }
        fn main() {
            let s := IncStep()
            var d := CollectSink()
            println(runStep<Int, Int, IncStep, CollectSink>(s, 41, mut d))
            println(d.sum)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "true\n42\n")
    }

    func testAdaptsGenericRequirementPropagationAndExplicitContractRejection() async throws {
        let positive = """
        typespec PureStep = object {
            @effects(Pure)
            fn go<T: Equatable>(x: T) -> Int
        }
        object PureImpl implements PureStep {
            public fn init() {}
            @effects(Pure)
            public fn go<U: Equatable>(x: U) -> Int = 1
        }
        @effects(Pure, Adapts)
        fn useAdapts<X: PureStep>(x: X) -> Int = x.go<Int>(1)
        @effects(Pure)
        fn usePure<X: PureStep>(x: X) -> Int = useAdapts<X>(x)
        fn main() {
            let p := PureImpl()
            println(usePure<PureImpl>(p))
        }
        """
        let out = try await run(positive)
        XCTAssertEqual(out, "1\n")

        let rejected = """
        typespec PureStep = object {
            @effects(Pure)
            fn go<T: Equatable>(x: T) -> Int
        }
        object LogId implements Equatable {
            public let v: Int
            @effects(Pure)
            public fn init(v: Int) { self.v := v }
            @effects(IO.Console)
            public operator ==(a: LogId, b: LogId) -> Bool {
                println("eq")
                return a.v == b.v
            }
        }
        object AD implements PureStep {
            @effects(Pure)
            public fn init() {}
            @effects(Pure, Adapts)
            public fn go<U: Equatable>(x: U) -> Int {
                if x == x { return 1 }
                return 0
            }
        }
        @effects(IO.Console)
        fn use<X: PureStep>(x: X, v: LogId) -> Int = x.go<LogId>(v)
        @effects(IO.Console)
        fn main() {
            let l := LogId(v: 1)
            let a := AD()
            println(use<AD>(a, l))
        }
        """
        assertCompileError(rejected) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("exceeding requirement") || reason.contains("@effects(Pure)"), reason)
        }
    }

    // MARK: - Diagnostics & Forbidden Forms

    func testGenericRequirementParserRejections() throws {
        try assertParseError(
            "typespec S = object { operator +<T>(a: Self, b: Self) -> Self }\nfn main() {}",
            messageContaining: "cannot declare generic type parameters"
        )
        do {
            try check("typespec S = object { fn f<T>(x: Int := 1) -> Int }\nfn main() {}")
            XCTFail("Expected error for default parameter value")
        } catch let error as LilaParseError {
            XCTAssertTrue(error.message.contains("Default parameter values"))
        } catch let error as LilaCompileError {
            XCTAssertTrue(error.description.contains("Default parameter values"))
        }
        try assertParseError(
            "typespec S = object { fn f<comptime N: Int, T>(x: T) -> Int }\nfn main() {}",
            messageContaining: "type parameters must come before compile-time parameters"
        )
    }

    func testGenericRequirementConformanceAndDispatchDiagnostics() throws {
        assertCompileError("""
        typespec S = object { fn f<T: Formattable>(x: T) -> Int }
        object O implements S { public fn f(x: String) -> Int = 1 }
        fn main() {}
        """) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("generic parameter"))
        }

        assertCompileError("""
        typespec S = object { fn f<T>(x: T) -> Int }
        object O implements S { public fn f<local? U>(x: U) -> Int = 1 }
        fn main() {}
        """) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("'local?'"))
        }

        assertCompileError("""
        typespec S = object { fn f<comptime N: Int>(x: Int) -> Int }
        object O implements S { public fn f<comptime N: String>(x: Int) -> Int = 1 }
        fn main() {}
        """) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("compile-time parameter"))
        }

        assertCompileError("""
        typespec S = object { fn f<T: Formattable>(x: T) -> Int }
        object O implements S { public fn f<U: Equatable>(x: U) -> Int = 1 }
        fn main() {}
        """) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("bound"))
        }

        assertCompileError("""
        typespec S = object { take fn f<T: Copyable>(x: T) -> Int }
        object O implements S { public fn f<U: Copyable>(x: U) -> Int = 1 }
        fn main() {}
        """) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("take fn"))
        }

        assertCompileError("""
        typespec S = object { static fn f<T>(x: T) -> Int }
        object O implements S { public fn f<U>(x: U) -> Int = 1 }
        fn main() {}
        """) { error in
            guard case .conformanceViolation(_, _, let reason) = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
            XCTAssertTrue(reason.contains("missing static function"))
        }

        assertCompileError("""
        typespec Sink<In> = object { fn accept(item: In) -> Bool }
        typespec Step = object { fn push<D: Sink<Int>>(item: Int, down: mut D) -> Bool }
        object Bad { public fn init() {} }
        object St implements Step {
            public fn init() {}
            public fn push<D: Sink<Int>>(item: Int, down: mut D) -> Bool = true
        }
        fn bad<S: Step>(s: S, b: mut Bad) -> Bool { return s.push(1, mut b) }
        fn main() {}
        """) { error in
            guard case .constraintNotSatisfied = error.kind else {
                return XCTFail("expected constraintNotSatisfied, got \(error)")
            }
        }

        assertCompileError("""
        typespec A = object { fn f<T: Formattable>(x: T) -> Int }
        typespec B = object { fn f<U: Equatable>(x: U) -> Int }
        typespec AB = A & B
        fn main() {}
        """) { error in
            guard case .conflictingConformance = error.kind else {
                return XCTFail("expected conflictingConformance, got \(error)")
            }
        }

        assertCompileError("""
        typespec S<T> = object { fn f<T>(x: Int) -> Int }
        fn main() {}
        """) { error in
            guard case .duplicateTypeParameter(let name) = error.kind else {
                return XCTFail("expected duplicateTypeParameter, got \(error)")
            }
            XCTAssertEqual(name, "T")
        }

        assertCompileError("""
        typespec S = object { fn f<local? T: Number>(x: T) -> Int }
        fn main() {}
        """) { error in
            guard case .pointerError(let message) = error.kind else {
                return XCTFail("expected pointerError, got \(error)")
            }
            XCTAssertTrue(message.contains("implies 'Escapable'"))
        }

        assertCompileError("""
        typespec S = object { fn f<local? T>(x: view T) -> Int }
        fn main() {}
        """) { error in
            guard case .pointerError(let message) = error.kind else {
                return XCTFail("expected pointerError, got \(error)")
            }
            XCTAssertTrue(message.contains("cannot apply 'view' directly"))
        }
    }

    func testGenericRequirementCacheDTORoundTrip() throws {
        let params: [LilaTypeParam] = [
            LilaTypeParam(
                name: "T",
                constraint: .named(name: "Formattable", typeArgs: [])
            ),
            LilaTypeParam(name: "N", kind: .comptimeValue(.int64)),
        ]
        let members: [LilaTypespecMember] = [
            .method(
                annotations: .empty,
                isMutating: false,
                isConsuming: false,
                name: "visit",
                typeParams: params,
                params: [LilaParam(name: "item", type: .custom("T"))],
                returnType: .int64,
                defaultImpl: nil
            ),
            .staticMethod(
                annotations: .empty,
                name: "build",
                typeParams: [LilaTypeParam(name: "U", constraint: .named(name: "Equatable", typeArgs: []))],
                params: [LilaParam(name: "value", type: .custom("U"))],
                returnType: .selfType,
                defaultImpl: nil
            ),
        ]
        for member in members {
            let dto = member.toCacheDTO()
            let data = try PropertyListEncoder().encode(dto)
            let decoded = try PropertyListDecoder().decode(LilaCacheLilaTypespecMemberDTO.self, from: data)
            XCTAssertEqual(decoded.toModel(), member)
        }
    }
}
