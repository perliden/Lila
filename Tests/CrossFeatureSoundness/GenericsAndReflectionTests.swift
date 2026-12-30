import XCTest
@testable import LilaCompiler

final class GenericsAndReflectionTests: LilaTestCase {
    // MARK: - 1. Fixed-point classification cycles

    func testPOS_mutuallyRecursiveUnionsGreatestFixedPoint() throws {
        let source = """
        union Expr<T> =
            | Lit(v: T)
            | Block(s: Stmt<T>)
        union Stmt<T> =
            | Eval(e: Expr<T>)
            | Empty

        fn requireFrozen<T: Frozen>(x: T) -> T = x

        comptime {
            if not reflect.isEscapable(Expr<Int>) or not reflect.isCopyable(Expr<Int>) or not reflect.isNoDeinit(Expr<Int>) or not reflect.isFrozen(Expr<Int>) {
                compileError("mutually recursive value union must satisfy full Frozen lattice")
            }
            if not reflect.isFrozen(Stmt<Int>) {
                compileError("Stmt<Int> must satisfy Frozen")
            }
        }
        fn main() {
            let e: Expr<Int> := Expr<Int>.Lit(v: 42)
            let _shared: multiple const ptr Expr<Int> := requireFrozen(e)
        }
        """
        _ = try SoundnessTestSupport.compileAndVerifyIR(source, checkValueRecursiveLayouts: false)
    }

    func testNEG_mutuallyRecursiveUnionImpureMemberAndLocalParam() {
        // Query order 1: A first
        SoundnessTestSupport.assertCompileError("""
        struct Dropper { id: Int, deinit {} }
        union A = | Wrap(b: B)
        union B = | Leaf(d: Dropper) | Next(a: A)
        fn requireNoDeinit<T: NoDeinit>(x: T) {}
        fn main() {
            requireNoDeinit(A.Wrap(B.Leaf(Dropper(id: 1))))
        }
        """) { err in
            guard case .constraintNotSatisfied = err.kind else {
                return XCTFail("Expected constraintNotSatisfied, got \(err)")
            }
        }

        // Query order 2: B first
        SoundnessTestSupport.assertCompileError("""
        struct Dropper { id: Int, deinit {} }
        union A = | Wrap(b: B)
        union B = | Leaf(d: Dropper) | Next(a: A)
        fn requireNoDeinit<T: NoDeinit>(x: T) {}
        fn main() {
            requireNoDeinit(B.Leaf(Dropper(id: 1)))
        }
        """) { err in
            guard case .constraintNotSatisfied = err.kind else {
                return XCTFail("Expected constraintNotSatisfied, got \(err)")
            }
        }

        // Mutually recursive union declaring `<local? T>`
        SoundnessTestSupport.assertCompileError("""
        union A<local? T> = | Wrap(b: B<T>)
        union B<local? T> = | Leaf(v: T) | Next(a: A<T>)
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }
    }

    // MARK: - 2. `<local? T>` & orthogonal `NoDeinit`

    func testRUN_conditionallyLocalGenericsAndEquality() async throws {
        let source = """
        local object Guard<local? T> {
            let v: T
            public fn init(v: T) { self.v := v }
            deinit {}
        }

        fn acceptNoDeinit<local? T: NoDeinit>(x: T) -> Bool = true
        fn acceptCopyable<local? T: Copyable>(x: T) -> Bool = true

        fn main() {
            var n := 7
            {
                let vn: view Int := n
                let ov: Optional<view Int> := Some(vn)
                let ov2: Optional<view Int> := Some(vn)
                println(ov == ov2)
                println((ov, "ok") == (ov2, "ok"))
                println(acceptNoDeinit(ov))
                println(acceptCopyable(ov))
            }
            let mn: mut Int := mut n
            let _ := acceptNoDeinit(mn)
            comptime {
                if not reflect.isLocal(Optional<view Int>) or not reflect.isCopyable(Optional<view Int>) or not reflect.isNoDeinit(Optional<view Int>) or reflect.hasDeinit(Optional<view Int>) or reflect.isFrozen(Optional<view Int>) {
                    compileError("Optional<view Int> lattice mismatch")
                }
                if not reflect.isLocal(Guard<view Int>) or reflect.isCopyable(Guard<view Int>) or reflect.isNoDeinit(Guard<view Int>) or not reflect.hasDeinit(Guard<view Int>) {
                    compileError("Guard<view Int> lattice mismatch")
                }
            }
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "true\ntrue\ntrue\ntrue\n")
    }

    func testNEG_localQuestionBoundsSyncAndBuiltInEquatable() {
        // `<local? T: Escapable>` rejected
        SoundnessTestSupport.assertCompileError("""
        fn bad<local? T: Escapable>(x: T) {}
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Passing Guard<view Int> (has deinit) to `<local? T: NoDeinit>`
        SoundnessTestSupport.assertCompileError("""
        local object Guard<local? T> {
            let v: T
            public fn init(v: T) { self.v := v }
            deinit {}
        }
        fn f<local? T: NoDeinit>(x: T) {}
        fn main() {
            let n := 1
            let g := Guard<view Int>(n)
            f(g)
        }
        """) { err in
            guard case .constraintNotSatisfied = err.kind else {
                return XCTFail("Expected constraintNotSatisfied, got \(err)")
            }
        }

        // `==` on `Optional<mut Int>`
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            var a := 1
            let o1: Optional<mut Int> := Some(mut a)
            let o2: Optional<mut Int> := None
            let _ := o1 == o2
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Regression: `local struct MutWrap implements Equatable` rejected at conformance check
        SoundnessTestSupport.assertCompileError("""
        local struct MutWrap implements Equatable {
            m: mut Int
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(err)")
            }
        }

        // Regression: `isolated object Iso implements Equatable` rejected at conformance check
        SoundnessTestSupport.assertCompileError("""
        isolated object Iso implements Equatable {
            var x: Int := 0
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(err)")
            }
        }
    }

    // MARK: - 3. Monomorphization-deferred checks

    func testNEG_monomorphizationSyncBehindSingleConstPtrAndImpureTypespec() {
        // Regression: `single const ptr Array<T>` with T = sync mut ptr Counter caught even without return value transfer
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn bad<T>() -> single const ptr Array<T> {
            panic("unreachable")
        }
        fn main() {
            let _ := bad<sync mut ptr Counter>()
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Calling generic over effect-agnostic typespec from `@effects(Pure)` with impure implementor
        SoundnessTestSupport.assertCompileError("""
        typespec Ping = object { fn ping() -> Int }
        struct Impure implements Ping {
            x: Int
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                return XCTFail("Expected conformanceViolation, got \(err)")
            }
        }

        SoundnessTestSupport.assertCompileError("""
        typespec Ping = object { fn ping() -> Int }
        object Impure implements Ping {
            let x: Int
            public fn init(x: Int) { self.x := x }
            @effects(IO.Console, Blocking)
            public fn ping() -> Int {
                println("ping")
                return self.x
            }
        }
        @effects(Pure)
        fn callPing<T: Ping>(p: T) -> Int = p.ping()
        fn main() {
            let _ := callPing(Impure(1))
        }
        """) { err in
            guard case .pureViolation = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }
    }

    // MARK: - 4. `comptime` Reflection (`reflect.*`) Full Parity Matrix

    func testPOS_reflectFullParityMatrixAndRegressions() throws {
        let source = """
        synchronized object Counter {
            public let limit: Int := 10
            var count: Int := 0
            public fn get() -> Int = self.count
        }

        isolated object IsoBox {
            var v: Int := 0
            public fn get() -> Int = self.v
        }

        @effects(Pure)
        union PureUnion =
            | A(v: Int)
            | B

        struct LoudGeneric<T> {
            v: T
            deinit { println("loud") }
        }

        fn fWithView(x: view Int) -> Int = 0

        @effects(IO.Console)
        fn impureFn() -> Void {}

        comptime {
            // Regression: Frozen => Escapable for plain function type with borrow param
            if not reflect.isEscapable((view Int) -> Int) or reflect.isLocal((view Int) -> Int) {
                compileError("plain function type with borrow param must be Escapable")
            }
            if not reflect.isFrozen(@effects(Pure) (view Int) -> Int) {
                compileError("plain function type must be Frozen")
            }
            if reflect.isFrozen(single const ptr @effects(Pure) (Int) -> Int) {
                compileError("erased closure type must NOT be Frozen")
            }

            // Regression: uninstantiated generic struct deinitSideEffects must NOT be stale [Pure]
            let loudEff := reflect.deinitSideEffects(LoudGeneric<Int>)
            if loudEff.count() == 0 or loudEff[0] == ReflectSideEffect.Pure {
                compileError("uninstantiated generic struct LoudGeneric<Int> must report impure deinitSideEffects")
            }

            // Regression: pointer-wrapped closure & union effects
            if not reflect.isPure(single const ptr @effects(Pure) (Int) -> Int) {
                compileError("Tier 2 pure closure must report isPure == true")
            }
            if not reflect.isPure(view @effects(Pure) (Int) -> Int) {
                compileError("Tier 3 pure closure must report isPure == true")
            }
            if not reflect.isPure(PureUnion) {
                compileError("PureUnion must report isPure == true")
            }

            // Sync / Link / Single pointer parity
            if reflect.pointerAccess(sync mut ptr Counter) != ReflectPointerAccess.Sync or not reflect.isPointerMutable(sync mut ptr Counter) or reflect.isPointerMutable(sync const ptr Counter) {
                compileError("sync pointer reflection mismatch")
            }
            if not reflect.isNoDeinit(sync mut ptr Counter) or reflect.isFrozen(sync mut ptr Counter) {
                compileError("sync mut ptr lattice mismatch")
            }
            if reflect.pointerAccess(link Int) != ReflectPointerAccess.Isolated or not reflect.isPointerMutable(link Int) or not reflect.isNoDeinit(link Int) or reflect.isFrozen(link Int) {
                compileError("link pointer reflection mismatch")
            }
            if not reflect.isNoDeinit(single const ptr Int) or reflect.isFrozen(single const ptr Int) {
                compileError("single const ptr Int lattice mismatch")
            }
            if not reflect.isTuple((Int, String)) or reflect.tupleArity((Int, String)) != 2 {
                compileError("tuple reflection mismatch")
            }
            if not reflect.hasSideEffect(impureFn, ReflectSideEffect.IOConsole) {
                compileError("impureFn must have IOConsole")
            }
        }

        fn main() {}
        """
        _ = try SoundnessTestSupport.compileAndVerifyIR(source, checkValueRecursiveLayouts: false)
    }

    func testNEG_reflectIsPointerMutableOnNonPointerThrows() {
        do {
            try LilaRunner.checkOnly(files: [LilaSourceFile(name: "main.lila", source: """
            comptime {
                let _ := reflect.isPointerMutable(Int)
            }
            fn main() {}
            """)])
            XCTFail("Expected comptimeError")
        } catch let err as LilaCompileError {
            guard case .comptimeError = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)")
        }
    }
}
