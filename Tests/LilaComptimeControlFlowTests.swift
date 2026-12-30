import XCTest
@testable import LilaCompiler

final class LilaComptimeControlFlowTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func compileAndGetWarnings(_ source: String) throws -> [LilaCompileWarning] {
        try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: source)]
        )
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

    private func assertContains(
        _ haystack: String,
        _ needle: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            haystack.localizedCaseInsensitiveContains(needle),
            "expected '\(haystack)' to contain '\(needle)'",
            file: file,
            line: line
        )
    }

    // MARK: - Must Accept: Basic comptime if / else if / else

    func testBasicComptimeIfElseIfElseAndShortCircuit() async throws {
        let source = """
        let FLAG_A: Bool := true

        fn pick() -> Int {
            comptime if FLAG_A {
                return 10
            } else if undeclaredSelector() {
                return 20
            } else {
                return 30
            }
        }

        fn noElseNoOp() -> Int {
            var x: Int := 7
            comptime if false {
                x := 999
                undefinedCall()
            }
            return x
        }

        fn elseIfSecondTaken() -> Int {
            var x: Int := 0
            comptime if false {
                x := 1
            } else if true {
                x := 2
            } else {
                x := 3
            }
            return x
        }

        fn main() {
            println(pick())
            println(noElseNoOp())
            println(elseIfSecondTaken())
        }
        """
        try await assertEqualAsync(try await run(source), "10\n7\n2\n")
    }

    // MARK: - Must Accept: Dead-Branch Skipping Across All Stages

    func testDeadBranchSkipsUndeclaredAndTypespecBounds() async throws {
        let source = """
        fn needsCopyable<T: Copyable>(x: T) -> Int {
            return 1
        }
        fn needsFrozen<T: Frozen>(x: T) -> Int {
            return 2
        }
        fn needsNoDeinit<T: NoDeinit>(x: T) -> Int {
            return 3
        }
        fn needsEscapable<T: Escapable>(x: T) -> Int {
            return 4
        }

        fn choose<T>(x: T) -> Int {
            comptime if reflect.isCopyable(T) {
                return needsCopyable<T>(x)
            } else {
                comptime if false {
                    totallyMissingSymbol(x)
                    let _: NoSuchType := x
                    let _ := needsFrozen<T>(x)
                    let _ := needsNoDeinit<T>(x)
                    let _ := needsEscapable<T>(x)
                }
                return 99
            }
        }

        object Owned {
            public let id: Int
            deinit {}
        }

        fn main() {
            println(choose<Int>(42))
            let p: single mut ptr Owned := Owned(id: 5)
            println(choose<single mut ptr Owned>(p))
        }
        """
        try await assertEqualAsync(try await run(source), "1\n99\n")
    }

    func testDeadBranchSkipsOwnershipEffectsInnerControlFlowAndCompileError() async throws {
        let source = """
        var globalMut: Int := 0

        @effects(Pure)
        fn pureWithDisabledTrace(x: Int) -> Int {
            comptime if false {
                println("trace")
                globalMut := 1
                compileError("dead boom")
                let y := 123
            }
            return x * 2
        }

        synchronized object Guarded {
            var v: Int := 0
            public mutating fn set(x: Int) {
                comptime if false {
                    println("io inside sync")
                    globalMut := x
                }
                self.v := x
            }
            public fn get() -> Int = self.v
        }

        fn describeMutability<T>() -> String {
            comptime if reflect.isPointer(T) {
                comptime if reflect.isPointerMutable(T) {
                    return "mut"
                } else {
                    return "const"
                }
            } else {
                comptime if false {
                    let _ := reflect.isPointerMutable(T)
                    let u: Optional<Int> := Some(1)
                    match u {
                        Some(n) => println(n)
                    }
                    return 123
                }
                return "value"
            }
        }

        @effects(Pure)
        fn deadStrictnessSilent() -> Int {
            comptime if false {
                let unusedDead: Int := 1
                let ignoredResult: Result<Int, String> := Ok(1)
                let _ := try ignoredResult
                Debug.println("dead debug")
                return "wrong"
            }
            return 7
        }

        fn main() {
            println(pureWithDisabledTrace(21))
            var g := Guarded(v: 0)
            g.set(11)
            println(g.get())
            println(describeMutability<Int>())
            println(describeMutability<single mut ptr Int>())
            println(describeMutability<single const ptr Int>())
            println(deadStrictnessSilent())
        }
        """
        try await assertEqualAsync(try await run(source), "42\n11\nvalue\nmut\nconst\n7\n")
    }

    func testDeadBranchGenericNotMonomorphized() async throws {
        let source = """
        fn boomGeneric<T>() -> Int {
            comptime {
                compileError("should not monomorphize")
            }
            return 0
        }

        fn pick<T>() -> Int {
            comptime if reflect.kind(T) == "primitive" {
                return 5
            } else {
                return boomGeneric<T>()
            }
        }

        fn main() {
            println(pick<Int>())
        }
        """
        try await assertEqualAsync(try await run(source), "5\n")
    }

    // MARK: - Must Accept: Block Scoping, Flow-Sensitive State, fn init, Loops

    func testBlockScopingOuterVarDeinitDefiniteReturnAndNoBranchJoin() async throws {
        let source = """
        object Dropper {
            public let tag: Int
            deinit {
                println("drop")
            }
        }

        fn takeOnlyInDeadBranch() -> Int {
            var p: single mut ptr Int := 77
            comptime if false {
                let _ := take p
            }
            let _ := take p
            return 77
        }

        fn definiteReturnFromWinner() -> Int {
            comptime if true {
                return 12
            } else {
                let x := 1
            }
            println("after diverging comptime if")
            return 99
        }

        object InitBox {
            public let x: Int
            public fn init(v: Int) {
                comptime if true {
                    self.x := v
                } else {
                    let unused := 0
                }
            }
        }

        fn scopedDeinit() {
            var out: Int := 0
            comptime if true {
                let d := Dropper(tag: 1)
                out := d.tag + 4
            }
            println(out)
        }

        fn loopControl() -> Int {
            var sum: Int := 0
            var i: Int := 0
            while i < 5 {
                i := i + 1
                comptime if true {
                    if i == 2 {
                        continue
                    }
                    if i == 4 {
                        break
                    }
                }
                sum := sum + i
            }
            return sum
        }

        fn main() {
            println(takeOnlyInDeadBranch())
            println(definiteReturnFromWinner())
            let b := InitBox(v: 8)
            println(b.x)
            scopedDeinit()
            println(loopControl())
        }
        """
        try await assertEqualAsync(try await run(source), "77\n12\n8\ndrop\n5\n4\n")
    }

    // MARK: - Must Accept: comptime match

    func testComptimeMatchPointerAccessAndExhaustiveDomains() async throws {
        let source = """
        fn classifyPtr<T>() -> String {
            comptime match reflect.pointerAccess(T) {
                ReflectPointerAccess.Single      => return "single"
                ReflectPointerAccess.Multiple    => return "multiple"
                ReflectPointerAccess.Sync        => return "sync"
                ReflectPointerAccess.Isolated    => return "isolated"
                ReflectPointerAccess.Local       => return "local"
                ReflectPointerAccess.NotAPointer => return "none"
            }
        }

        fn matchBool<comptime B: Bool>() -> Int {
            comptime match B {
                true => return 1
                false => return 0
            }
        }

        fn matchInt<comptime N: Int>() -> String {
            comptime match N {
                0 => return "zero"
                1 => return "one"
                _ => return "many"
            }
        }

        fn matchString<comptime S: String>() -> Int {
            comptime match S {
                "a" => return 10
                "b" => return 20
                _ => return 30
            }
        }

        fn main() {
            println(classifyPtr<single mut ptr Int>())
            println(classifyPtr<multiple const ptr Int>())
            println(classifyPtr<Int>())
            println(matchBool<true>())
            println(matchBool<false>())
            println(matchInt<0>())
            println(matchInt<5>())
            println(matchString<"b">())
        }
        """
        try await assertEqualAsync(try await run(source), "single\nmultiple\nnone\n1\n0\nzero\nmany\n20\n")
    }

    func testComptimeMatchNestedPatternsPayloadBindingsAndLazyGuards() async throws {
        let source = """
        union Payload =
            | Empty
            | Pair(a: Int, b: Int)

        comptime fn makePayload() -> (Bool, Payload) {
            return (true, Pair(a: 6, b: 7))
        }

        fn usePayload() -> Int {
            comptime match makePayload() {
                (false, _) if undeclaredInSkippedGuard() => return -1
                (true, Empty) if 1 / 0 == 0 => return -2
                (true, Pair(a, b)) if a + b == 13 => {
                    comptime if a == 6 {
                        return a * b
                    }
                    return 0
                }
                (true, Pair(_, _)) if badTrailingGuard() => return -3
                _ => return -4
            }
        }

        fn main() {
            println(usePayload())
        }
        """
        try await assertEqualAsync(try await run(source), "42\n")
    }

    // MARK: - Must Accept: Forward comptime fn, where/global constants, comptime blocks, callerSideEffects

    func testForwardComptimeFnWhereAndTopLevelComptimeBlocks() async throws {
        let source = """
        let ENABLE_FAST: Bool := true

        comptime {
            comptime if ENABLE_FAST {
                let x: Int := 1
                if x != 1 {
                    compileError("impossible")
                }
            } else {
                compileError("should be skipped")
            }
        }

        fn run() -> Int {
            comptime if isEven(4) {
                comptime if LIMIT > 10 {
                    Debug.println("comptime debug")
                    return LIMIT
                }
            }
            return 0
        } where {
            let LIMIT: Int := 16
        }

        comptime fn isEven(n: Int) -> Bool {
            comptime if reflect.kind(Int) == "primitive" {
                return n mod 2 == 0
            } else {
                return false
            }
        }

        @effects(Contained)
        fn callerAware(take comptime job: single const ptr @effects(Pure) Invocation<Int>) -> Int {
            comptime if reflect.callerPermitsSideEffect(ReflectSideEffect.IOConsole) {
                return 1
            } else {
                return 2
            }
        }

        @effects(Pure)
        fn pureJob() -> Int = 1

        @effects(Contained)
        fn callPure() -> Int {
            var job: single const ptr @effects(Pure) Invocation<Int> := invocation pureJob()
            return callerAware(take job)
        }

        @effects(IO.Console)
        fn callIO() -> Int {
            var job: single const ptr @effects(Pure) Invocation<Int> := invocation pureJob()
            return callerAware(take job)
        }

        fn main() {
            comptime {
                comptime if true {
                    let ok := 1
                }
            }
            println(run())
            println(callPure())
            println(callIO())
        }
        """
        try await assertEqualAsync(try await run(source), "16\n2\n1\n")
    }

    // MARK: - Must Accept: Template-level strictness lint aggregation

    func testTemplateStrictnessAggregatesAcrossSpecializations() throws {
        let source = """
        @strictness(laborious)
        module M {
            /// Logs when `T` is primitive.
            @effects(IO.Console)
            public fn maybeLog<T>(x: T, msg: String) -> Int {
                comptime if reflect.kind(T) == "primitive" {
                    println(msg)
                    return 1
                } else {
                    let _ := x
                    return 0
                }
            }
            /// Non-primitive test struct.
            public struct NonPrim {
                v: Int
            }
        }

        open M

        @effects(IO.Console)
        fn main() {
            let _ := maybeLog<Int>(1, "hi")
            let _ := maybeLog<NonPrim>(NonPrim(v: 2), "unused-here")
        }
        """
        let warnings = try compileAndGetWarnings(source)
        XCTAssertTrue(warnings.isEmpty, "expected no false strictness warnings, got \(warnings.map(\.message))")
    }

    // MARK: - Must Accept: Callable Contexts, Pipelines & Pure-Read Conditions

    func testAllCallableContextsPipelinesAndPureReadConditions() async throws {
        let source = """
        object Vec {
            public let x: Int
            public operator +(lhs: Self, rhs: Self) -> Self {
                comptime if true {
                    return Vec(x: lhs.x + rhs.x)
                }
                return Vec(x: 0)
            }
        }

        object Acc {
            var n: Int
            public fn init(n: Int) {
                comptime if true {
                    self.n := n
                }
            }
            public mutating fn add(d: Int) {
                comptime if true {
                    self.n := self.n + d
                }
            }
            public fn val() -> Int = self.n
            deinit {
                comptime if false {
                    println("dead deinit")
                }
            }
        }

        fn inc(x: Int) -> Int = x + 1

        fn pipelineAndClosure(v: Int) -> Int {
            let f := fn(a: Int) -> Int {
                comptime if true {
                    return a |> inc()
                }
                return 0
            }
            return helper(f(v))
        } where {
            fn helper(z: Int) -> Int {
                comptime if true {
                    return z * 2
                }
                return z
            }
        }

        comptime fn flag() -> Bool = true

        fn main() {
            var a := Acc(n: 2)
            a.add(3)
            let v := Vec(x: 1) + Vec(x: 4)
            if true and comptime flag() {
                println(a.val())
                println(v.x)
                println(pipelineAndClosure(4))
            }
        }
        """
        try await assertEqualAsync(try await run(source), "5\n5\n10\n")
    }

    // MARK: - Must Reject: Parse & Placement Rules

    func testRejectParseAndPlacementErrors() {
        // else comptime if
        assertParseError(
            """
            fn main() {
                comptime if true {
                } else comptime if false {
                }
            }
            """,
            messageContaining: "Unexpected 'comptime' after 'else'"
        )

        // next-line else
        assertParseError(
            """
            fn main() {
                comptime if true {
                }
                else {
                }
            }
            """,
            messageContaining: "else"
        )

        // next-line if after else
        assertParseError(
            """
            fn main() {
                comptime if true {
                } else
                if false {
                }
            }
            """,
            messageContaining: "if"
        )

        // comptime match in expression position
        assertParseError(
            """
            fn main() {
                let x := comptime match true {
                    true => 1
                    false => 2
                }
            }
            """,
            messageContaining: "statement"
        )

        // comptime if in expression position
        assertParseError(
            """
            fn main() {
                let x := comptime if true { 1 } else { 2 }
            }
            """,
            messageContaining: "statement"
        )

        // statement-level where on comptime if
        assertParseError(
            """
            fn main() {
                comptime if true {
                } where {
                    let X: Int := 1
                }
            }
            """,
            messageContaining: "where"
        )

        // statement-level where on comptime match
        assertParseError(
            """
            fn main() {
                comptime match true {
                    true => {}
                    false => {}
                } where {
                    let X: Int := 1
                }
            }
            """,
            messageContaining: "where"
        )
    }

    func testRejectTopLevelComptimeControlFlowOutsideBlock() async {
        await assertCompileError(
            """
            comptime if true {
            }
            fn main() {}
            """
        ) { error in
            XCTAssertNotNil(error.span)
        }
    }

    // MARK: - Must Reject: Typing, Scoping, Winning Branch & Immediate compileError

    func testRejectNonBoolConditionAndScopeLeak() async {
        await assertCompileError(
            """
            fn main() {
                comptime if 42 {
                    println("bad")
                }
            }
            """
        ) { error in
            self.assertContains(error.description, "must have type 'Bool'")
            XCTAssertNotNil(error.span)
        }

        await assertCompileError(
            """
            fn main() {
                comptime if true {
                    let inside: Int := 10
                }
                println(inside)
            }
            """
        ) { error in
            self.assertContains(error.description, "inside")
        }
    }

    func testRejectWinningBranchErrors() async {
        await assertCompileError(
            """
            @effects(Pure)
            fn f() -> Int {
                comptime if true {
                    println("bad")
                }
                return 0
            }
            fn main() {}
            """
        ) { error in
            self.assertContains(error.description, "Pure")
        }

        await assertCompileError(
            """
            fn main() {
                var p: single mut ptr Int := 1
                comptime if true {
                    println(take p)
                }
                println(p)
            }
            """
        ) { error in
            self.assertContains(error.description, "expected no marker")
        }
    }

    func testImmediateCompileErrorHaltsWithoutCascadingErrors() async {
        await assertCompileError(
            """
            fn requireFrozen<T>() -> Int {
                comptime if not reflect.isFrozen(T) {
                    compileError("T must be Frozen")
                }
                // Would fail if checking continued after immediate compileError
                let _: Int := totallyMissingAfterError()
                return "not an int"
            }
            object NotFrozen {
                var x: Int := 0
                deinit {}
            }
            fn main() {
                let _ := requireFrozen<NotFrozen>()
            }
            """
        ) { error in
            self.assertContains(error.description, "T must be Frozen")
            XCTAssertFalse(error.description.contains("totallyMissingAfterError"))
        }
    }

    // MARK: - Must Reject: Disallowed Selector Dependencies

    func testRejectDisallowedSelectorDependencies() async {
        // Runtime parameter
        await assertCompileError(
            """
            fn f(flag: Bool) -> Int {
                comptime if flag { return 1 }
                return 2
            }
            fn main() {}
            """
        ) { error in
            self.assertContains(error.description, "cannot depend on")
        }

        // Local let initialized with comptime <expr>
        await assertCompileError(
            """
            comptime fn compute() -> Bool = true
            fn f() -> Int {
                let flag := comptime compute()
                comptime if flag { return 1 }
                return 2
            }
            fn main() {}
            """
        ) { error in
            self.assertContains(error.description, "cannot depend on")
        }

        // Ordinary parameter of comptime fn
        await assertCompileError(
            """
            comptime fn f(flag: Bool) -> Int {
                comptime if flag { return 1 }
                return 2
            }
            fn main() {}
            """
        ) { error in
            self.assertContains(error.description, "comptime fn parameter")
        }

        // Mutable global var
        await assertCompileError(
            """
            var globalFlag: Bool := true
            fn f() -> Int {
                comptime if globalFlag { return 1 }
                return 2
            }
            fn main() {}
            """
        ) { error in
            self.assertContains(error.description, "global")
        }

        // Effectful global let
        await assertCompileError(
            """
            @effects(IO.Console)
            fn effectfulFlag() -> Bool {
                println("effect")
                return true
            }
            let nowFlag: Bool := effectfulFlag()
            fn f() -> Int {
                comptime if nowFlag { return 1 }
                return 2
            }
            fn main() {}
            """
        ) { error in
            self.assertContains(error.description, "cannot depend on")
        }
    }

    // MARK: - Must Reject: comptime match Restrictions

    func testRejectComptimeMatchInvalidScrutineePatternsAndEscapingReflect() async {
        // ReflectType scrutinee
        await assertCompileError(
            """
            fn f<T>() -> Int {
                comptime match reflect.typeOf(T) {
                    _ => return 0
                }
            }
            fn main() { let _ := f<Int>() }
            """
        ) { error in
            self.assertContains(error.description, "unsupported type")
        }

        // var pattern binding banned
        await assertCompileError(
            """
            fn main() {
                comptime match Some(1) {
                    Some(var n) => println(n)
                    None => {}
                }
            }
            """
        ) { error in
            self.assertContains(error.description, "'var' pattern bindings are not allowed")
        }

        // Non-exhaustive ReflectPointerAccess
        await assertCompileError(
            """
            fn f<T>() -> Int {
                comptime match reflect.pointerAccess(T) {
                    ReflectPointerAccess.Single      => return 1
                    ReflectPointerAccess.Multiple    => return 2
                    ReflectPointerAccess.Sync        => return 3
                    ReflectPointerAccess.Local       => return 4
                    ReflectPointerAccess.NotAPointer => return 5
                }
            }
            fn main() { let _ := f<Int>() }
            """
        ) { error in
            self.assertContains(error.description, "Isolated")
        }

        // Unreachable / duplicate pattern
        await assertCompileError(
            """
            fn main() {
                comptime match true {
                    true => println(1)
                    true => println(2)
                    false => println(3)
                }
            }
            """
        ) { error in
            self.assertContains(error.description, "unreachable")
        }

        // Unresolved variant in skipped arm pattern
        await assertCompileError(
            """
            fn f<T>() -> Int {
                comptime match reflect.pointerAccess(T) {
                    ReflectPointerAccess.Single      => return 1
                    ReflectPointerAccess.NoSuchKind  => return 2
                    _ => return 3
                }
            }
            fn main() { let _ := f<single mut ptr Int>() }
            """
        ) { error in
            self.assertContains(error.description, "NoSuchKind")
        }

        // Escaping ReflectType descriptor binding from comptime match
        await assertCompileError(
            """
            fn main() {
                comptime match true {
                    true => {
                        let escaped := reflect.typeOf(Int)
                        let _ := escaped
                    }
                    false => {}
                }
            }
            """
        ) { error in
            self.assertContains(error.description, "comptime")
        }
    }

    // MARK: - Must Reject: Cycles, Resource Limits & Aggregated Unused Parameter

    func testRejectCycleAndTemplateUnusedParameter() async {
        // Mutual recursion cycle across comptime if conditions
        await assertCompileError(
            """
            comptime fn ping() -> Bool {
                comptime if pong() { return true }
                return false
            }
            comptime fn pong() -> Bool {
                comptime if ping() { return true }
                return false
            }
            fn main() {
                comptime if ping() {
                    println(1)
                }
            }
            """
        ) { error in
            self.assertContains(error.description, "Circular dependency")
        }

        // 128-frame recursion depth limit
        await assertCompileError(
            """
            comptime fn infRec(n: Int) -> Bool {
                return infRec(n + 1)
            }
            fn main() {
                comptime if infRec(0) {
                    println(1)
                }
            }
            """
        ) { error in
            self.assertContains(error.description, "depth")
        }

        // Template-level unusedParameter when NO specialization uses the parameter
        await assertCompileError(
            """
            @strictness(laborious)
            @effects(Contained)
            fn neverUses<T>(unused: Int) -> Int {
                comptime if reflect.kind(T) == "primitive" {
                    return 1
                } else {
                    return 2
                }
            }
            struct S { x: Int }
            @effects(Contained)
            fn main() {
                let _ := neverUses<Int>(1)
                let _ := neverUses<S>(2)
            }
            """
        ) { error in
            self.assertContains(error.description, "unused")
        }
    }
}
