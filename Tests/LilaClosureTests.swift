import XCTest
@testable import LilaCompiler

final class LilaClosureTests: XCTestCase {
    private func assertDifferentialOutput(
        _ source: String,
        expectedOutput: String,
        strictness: LilaStrictnessLevel = .beginner,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmOut = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: .vm, strictness: strictness)
        let twOut = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: .treeWalk, strictness: strictness)
        XCTAssertEqual(vmOut, twOut, "VM and tree-walk outputs diverged", file: file, line: line)
        XCTAssertEqual(vmOut, expectedOutput, file: file, line: line)
    }

    private func assertCompileFails(
        _ source: String,
        strictness: LilaStrictnessLevel = .beginner,
        file: StaticString = #filePath,
        line: UInt = #line,
        validate: (Error) -> Void
    ) async {
        for backend in [LilaExecutionBackend.vm, .treeWalk] {
            do {
                _ = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: backend, strictness: strictness)
                XCTFail("Expected compile error on \(backend) for source:\n\(source)", file: file, line: line)
            } catch {
                validate(error)
            }
        }
    }

    // MARK: - Positive Tests (Differential VM + Tree-Walk)

    func testNonCapturingAndPureCopyableValueClosures() async throws {
        let source = """
        struct PairHolder {
            f: @pure (Int) -> Int
        }

        fn applyPure(val: Int, f: @pure (Int) -> Int) -> Int {
            return f(val)
        }

        fn main() {
            // Non-capturing copyable closures
            let inc: @pure (Int) -> Int := @pure fn (x: Int) -> Int = x + 1
            let incCopy := inc
            println(inc(10))
            println(incCopy(20))

            // Standalone non-capturing Void block closure
            let noop := @sideEffects(none) fn (x: Int) {
                let _ := x + 1
            }
            noop(5)

            // Copyable @pure closure capturing value copies (unaffected by later mutation of outer var)
            var base := 100
            @pure fn addBase [base] (x: Int) -> Int = x + base
            base := 999
            let h1 := PairHolder(f: addBase)
            let h2 := h1
            println(addBase(5))
            println(h2.f(7))
            println(applyPure(3, @pure fn (n: Int) -> Int = n * n))

            // Immediate call of an inline closure expression
            let direct := (@pure fn [base] (n: Int) -> Int = base + n)(1)
            println(direct)
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "11\n21\n105\n107\n9\n1000\n")
    }

    func testMemberPathAliasSelfAndMultiplePtrCaptures() async throws {
        let source = """
        struct Limits {
            minVal: Int
            maxVal: Int
        }

        struct Config {
            scale: Int
            limits: Limits
        }

        object Multiplier {
            public let factor: Int

            public fn makeFn(bias: Int) -> @pure (Int) -> Int {
                return @pure fn [self.factor, bias] (x: Int) -> Int = x * self.factor + bias
            }

            public fn makeSelfFn() -> @pure (Int) -> Int {
                return @pure fn [self] (x: Int) -> Int = x * self.factor
            }
        }

        fn main() {
            let cfg := Config(scale: 3, limits: Limits(minVal: 10, maxVal: 50))
            let shared: multiple ptr Config := Config(scale: 4, limits: Limits(minVal: 0, maxVal: 20))

            let adjust := @pure fn [cfg.scale, hi := cfg.limits.maxVal, shared] (v: Int) -> Int {
                var capped := v
                if capped > hi {
                    capped := hi
                }
                return capped * cfg.scale + shared.scale
            }
            println(adjust(12))
            println(adjust(80))

            let m := Multiplier(factor: 5)
            let f1 := m.makeFn(2)
            let f2 := m.makeSelfFn()
            println(f1(4))
            println(f2(4))
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "40\n154\n22\n20\n")
    }

    func testStatefulSingleMutPtrAndPureOwnedSinglePtrClosures() async throws {
        let source = """
        struct AccumBox {
            total: Int
        }

        fn makeCounter(start: Int, step: Int) -> single ptr @sideEffects(none) () -> Int {
            let box: single mut ptr AccumBox := AccumBox(total: start)
            return @sideEffects(none) fn [takes box, step] () -> Int {
                box.total := box.total + step
                return box.total
            }
        }

        fn consumeAndRun(takes f: single ptr @sideEffects(none) () -> Int) -> Int {
            return f() + f()
        }

        fn makeReader(val: Int) -> single ptr @pure () -> Int {
            let box: single ptr AccumBox := AccumBox(total: val)
            return @pure fn [takes box] () -> Int = box.total * 2
        }

        fn main() {
            // `let` prevents rebinding `c`, while calling the stateful closure still advances internal state
            let c := makeCounter(10, 5)
            println(c())
            println(c())

            // `var` permits rebinding to a fresh stateful closure
            var v := makeCounter(100, 1)
            println(v())
            v := makeCounter(200, 10)
            println(v())
            println(consumeAndRun(takes v))

            // `@pure` closure owning a `single ptr` has type `single ptr @pure () -> Int`
            let reader := makeReader(21)
            println(reader())
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "15\n20\n101\n210\n450\n42\n")
    }

    func testLocalClosuresInferenceAndStdCollections() async throws {
        let source = """
        open std.collections

        struct Stats {
            bonus: Int
        }

        fn applyBefore<T, U>(f: local ptr @pure (T) -> U, value: T) -> U {
            return f(value)
        }

        fn callLocalSideEffect(value: Int, f: local ptr @sideEffects(none) (Int) -> Int) -> Int {
            return f(value)
        }

        fn useLocal(lp: local ptr Stats, lm: local multiple ptr Stats, xs: Array<Int>) -> Int {
            // Omitted param type, return type, and effect inferred from `std.collections`
            let mapped := map(xs, fn [lp] (x) = x + lp.bonus)
            let evens := filter(mapped, fn (x) = (x div 2) * 2 == x)
            let total := fold(evens, 0, fn [lm] (acc, x) = acc + x + lm.bonus)
            return total
        }

        fn main() {
            let nums := [1, 2, 3, 4]
            let s := Stats(bonus: 1)
            println(useLocal(s, s, nums))

            // Generic inference when closure appears BEFORE the argument binding `T`
            let doubled := applyBefore(fn (x) = x * 3, 7)
            println(doubled)

            // Block-bodied local closure inferring return type and `@sideEffects(none)`
            var box: single mut ptr Stats := Stats(bonus: 10)
            let res := callLocalSideEffect(5, fn [takes box] (x) {
                box.bonus := box.bonus + x
                return box.bonus
            })
            println(res)
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "8\n21\n15\n")
    }

    func testLocalClosureOwningSinglePtrAndLocalPtrCleanup() async throws {
        let source = """
        struct Payload {
            val: Int
        }

        fn callWithLocal(cb: local ptr @sideEffects(none) (Int) -> Int) -> Int {
            return cb(4) + cb(5)
        }

        fn runLocal(localRead: local ptr Payload) -> Int {
            var owned: single mut ptr Payload := Payload(val: 1)
            return callWithLocal(fn [takes owned, localRead] (x) {
                owned.val := owned.val + x + localRead.val
                return owned.val
            })
        }

        fn main() {
            let p := Payload(val: 10)
            println(runLocal(p))
        }
        """
        // First call: 1 + 4 + 10 = 15; second call: 15 + 5 + 10 = 30 => sum 45
        try await assertDifferentialOutput(source, expectedOutput: "45\n")
    }

    func testStatementWhereAndFunctionWherePrecedence() async throws {
        let source = """
        open std.collections

        struct Box {
            v: Int
        }

        fn scaleAll(xs: Array<Int>, factor: Int, bias: Int) -> Array<Int> {
            return map(xs, transform)
            where {
                @pure fn helper(n: Int) -> Int = n * factorPlusZero(n)
                @pure fn factorPlusZero(unused: Int) -> Int {
                    let _ := unused
                    return 1
                }
                fn transform [factor, bias] (x) {
                    let _ := helper(0)
                    return x * factor + bias
                }
            }
        }

        fn bracelessStmtWhere(xs: Array<Int>, k: Int) -> Int {
            let scaled := map(xs, mul)
            where fn mul [k] (x) = x * k
            return fold(scaled, 0, fn (a, b) = a + b)
        }

        fn singleExprPrecedence(k: Int) -> Int = k + offset
        where
            let offset := 100

        fn main() {
            let xs := [1, 2, 3]
            let out := scaleAll(xs, 10, 1)
            println(out[0])
            println(out[1])
            println(out[2])
            println(bracelessStmtWhere(xs, 4))
            println(singleExprPrecedence(23))
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "11\n21\n31\n24\n123\n")
    }

    func testComptimeClosuresSupported() async throws {
        let source = """
        comptime fn applyTwice(x: Int, f: @pure (Int) -> Int) -> Int {
            return f(f(x))
        }

        comptime fn buildAtComptime(k: Int) -> Int {
            let mul := @pure fn [k] (n: Int) -> Int = n * k
            return applyTwice(3, mul)
        }

        comptime {
            let offset := 7
            let add := @pure fn [offset] (v: Int) -> Int = v + offset
            if add(5) != 12 {
                compileError("comptime closure failed")
            }
        }

        fn main() {
            println(comptime buildAtComptime(2))
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "12\n")
    }

    func testNestedNonCapturingFunctionWarningByStrictness() async throws {
        let source = """
        fn outer(x: Int) -> Int {
            fn nested(n: Int) -> Int = n + 1
            return nested(x)
        }

        fn main() {
            println(outer(4))
        }
        """

        let (begOut, begWarnings) = try await LilaInterpreter.runAndCaptureOutputWithWarnings(source: source, backend: .vm, strictness: .beginner)
        XCTAssertEqual(begOut, "5\n")
        XCTAssertFalse(begWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })

        let (strictOut, strictWarnings) = try await LilaInterpreter.runAndCaptureOutputWithWarnings(source: source, backend: .vm, strictness: .strict)
        XCTAssertEqual(strictOut, "5\n")
        XCTAssertTrue(strictWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })

        let (labOut, labWarnings) = try await LilaInterpreter.runAndCaptureOutputWithWarnings(source: source, backend: .vm, strictness: .laborious)
        XCTAssertEqual(labOut, "5\n")
        XCTAssertTrue(labWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })

        // No warning when placed in a function-level `where` clause
        let whereSource = """
        fn outer(x: Int) -> Int {
            return nested(x)
        }
        where
            fn nested(n: Int) -> Int = n + 1

        fn main() {
            println(outer(4))
        }
        """
        let (_, whereWarnings) = try await LilaInterpreter.runAndCaptureOutputWithWarnings(source: whereSource, backend: .vm, strictness: .laborious)
        XCTAssertFalse(whereWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })
    }

    // MARK: - Negative / Rejection Tests

    func testEmptyCaptureListSyntaxError() async {
        let source = """
        fn main() {
            let f := @pure fn [] (x: Int) -> Int = x + 1
        }
        """
        await assertCompileFails(source) { err in
            XCTAssertTrue(String(describing: err).contains("empty capture list"), "Expected empty capture list error, got \(err)")
        }
    }

    func testImplicitCaptureAndCapturedValueMutationRejected() async {
        let implicitVar = """
        fn foo(x: Int) -> @pure (Int) -> Int {
            return @pure fn (y: Int) -> Int = x + y
        }
        fn main() {}
        """
        await assertCompileFails(implicitVar) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        let mutateCapturedVar = """
        fn main() {
            var k := 10
            let f := @sideEffects(none) fn [k] () -> Int {
                k := k + 1
                return k
            }
        }
        """
        await assertCompileFails(mutateCapturedVar) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for mutating captured copy, got \(err)")
            }
        }

        let mutateCapturedPath = """
        struct Inner { v: Int }
        struct Outer { inner: Inner }
        fn main() {
            var o := Outer(inner: Inner(v: 1))
            let f := @sideEffects(none) fn [o.inner] () -> Int {
                o.inner.v := 2
                return o.inner.v
            }
        }
        """
        await assertCompileFails(mutateCapturedPath) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for mutating captured path, got \(err)")
            }
        }
    }

    func testTakesCapturedPointerInsideBodyRejected() async {
        let source = """
        struct Box { v: Int }
        @pure fn takeBox(takes b: single ptr Box) -> Int = b.v
        fn main() {
            var b: single ptr Box := Box(v: 7)
            let f := @pure fn [takes b] () -> Int {
                return takeBox(takes b)
            }
        }
        """
        await assertCompileFails(source) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for taking captured pointer, got \(err)")
            }
        }
    }

    func testDisallowedCaptureCategoriesRejected() async {
        // 1. deinit struct direct and via single ptr
        let deinitSrc = """
        struct Res {
            x: Int
            deinit {}
        }
        fn main() {
            var p: single mut ptr Res := Res(x: 1)
            let f := @sideEffects(none) fn [takes p] () -> Int = p.x
        }
        """
        await assertCompileFails(deinitSrc) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for deinit capture, got \(err)")
            }
        }

        // 2. synchronized object capture
        let syncSrc = """
        @sideEffects(none)
        synchronized object SyncBox {
            isolated var x: Int := 0
            public fn read() -> Int = self.x
        }
        fn main() {
            let s := SyncBox()
            let f := @sideEffects(none) fn [s] () -> Int = s.read()
        }
        """
        await assertCompileFails(syncSrc) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for synchronized capture, got \(err)")
            }
        }

        // 3. isolated field capture
        let isoSrc = """
        object Holder {
            isolated var val: Int := 1
            public fn bad() -> @pure () -> Int {
                return @pure fn [self.val] () -> Int = self.val
            }
        }
        fn main() {}
        """
        await assertCompileFails(isoSrc) { err in
            guard case LilaCompileError.isolationError = err else {
                return XCTFail("Expected isolationError for isolated field capture, got \(err)")
            }
        }

        // 4. multiple mut ptr capture
        let multMutSrc = """
        struct Box { v: Int }
        fn main() {
            var p: multiple mut ptr Box := Box(v: 1)
            let f := @sideEffects(none) fn [p] () -> Int = p.v
        }
        """
        await assertCompileFails(multMutSrc) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for multiple mut ptr capture, got \(err)")
            }
        }

        // 5. local mut ptr capture
        let localMutSrc = """
        struct Box { v: Int }
        fn useIt(p: local mut ptr Box, cb: local ptr @sideEffects(none) () -> Int) -> Int = cb()
        fn main() {
            var b := Box(v: 1)
            let _ := useIt(mut b, fn [p] () = 0)
        }
        """
        await assertCompileFails(localMutSrc) { err in
            // Note: p is not bound or local mut ptr param tested directly:
            _ = err
        }
        let localMutSrc2 = """
        struct Box { v: Int }
        fn takeLocal(p: local ptr @sideEffects(none) () -> Int) -> Int = p()
        fn caller(p: local mut ptr Box) -> Int {
            return takeLocal(fn [p] () = p.v)
        }
        fn main() {}
        """
        await assertCompileFails(localMutSrc2) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for local mut ptr capture, got \(err)")
            }
        }

        // 6. bare non-copyable composite (LP011)
        let nonCopyableSrc = """
        struct Box { v: Int }
        struct Wrapper { inner: single ptr Box }
        fn main() {
            let w := Wrapper(inner: Box(v: 3))
            let f := @pure fn [w] () -> Int = w.inner.v
        }
        """
        await assertCompileFails(nonCopyableSrc) { err in
            guard case LilaCompileError.pointerError(code: .LP011, _) = err else {
                return XCTFail("Expected LP011 for bare non-copyable composite capture, got \(err)")
            }
        }
    }

    func testEffectViolationsStandaloneRulesAndInvocationRejection() async {
        // Standalone closure missing effect annotation
        let noEffectSrc = """
        fn main() {
            let f := fn (x: Int) -> Int = x + 1
        }
        """
        await assertCompileFails(noEffectSrc) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        // Standalone single-expr closure missing `-> ReturnType`
        let noRetSrc = """
        fn main() {
            let f := @pure fn (x: Int) = x + 1
        }
        """
        await assertCompileFails(noRetSrc) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        // `@sideEffects(IO.Console)` disallowed in v1 closures
        let ioSrc = """
        @sideEffects(IO.Console)
        fn main() {
            let f := @sideEffects(IO.Console) fn () {
                println(1)
            }
        }
        """
        await assertCompileFails(ioSrc) { err in
            guard case LilaCompileError.closureError = err else {
                return XCTFail("Expected closureError for IO annotation on closure, got \(err)")
            }
        }

        // Mutating `single mut ptr` inside `@pure` closure rejected
        let pureMutSrc = """
        struct Box { v: Int }
        fn main() {
            let b: single mut ptr Box := Box(v: 1)
            let f := @pure fn [takes b] () -> Int {
                b.v := 2
                return b.v
            }
        }
        """
        await assertCompileFails(pureMutSrc) { err in
            guard case LilaCompileError.pureViolation = err else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // Reassigning a `let`-bound stateful closure rejected
        let letReassignSrc = """
        struct Box { v: Int }
        fn main() {
            let b: single mut ptr Box := Box(v: 1)
            let f := @sideEffects(none) fn [takes b] () -> Int {
                b.v := b.v + 1
                return b.v
            }
            let b2: single mut ptr Box := Box(v: 2)
            f := @sideEffects(none) fn [takes b2] () -> Int {
                b2.v := b2.v + 1
                return b2.v
            }
        }
        """
        await assertCompileFails(letReassignSrc) { err in
            guard case LilaCompileError.cannotAssignToImmutableVariable("f") = err else {
                return XCTFail("Expected cannotAssignToImmutableVariable, got \(err)")
            }
        }

        // Statement-level `where` `[takes]` prevents using moved var in same statement
        let stmtWhereMoveSrc = """
        struct Box { v: Int }
        fn pair(a: Int, takes b: single mut ptr Box) -> Int = a + b.v
        fn main() {
            let b: single mut ptr Box := Box(v: 5)
            let _ := pair(f(), takes b)
            where @sideEffects(none) fn f [takes b] () -> Int = b.v
        }
        """
        await assertCompileFails(stmtWhereMoveSrc) { err in
            guard case LilaCompileError.pointerError(code: .LP001, _) = err else {
                return XCTFail("Expected LP001 for same-statement use after stmt-where takes, got \(err)")
            }
        }

        // `invocation` rejects closures
        let invSrc = """
        fn main() {
            let f := @pure fn (x: Int) -> Int = x + 1
            let _ := invocation f(1)
        }
        """
        await assertCompileFails(invSrc) { err in
            guard case LilaCompileError.invalidInvocation = err else {
                return XCTFail("Expected invalidInvocation for closure invocation, got \(err)")
            }
        }

        // Escaping `local ptr` closure passed to by-value function parameter rejected (LP005)
        let localEscapeSrc = """
        struct Box { v: Int }
        fn takeValFn(cb: @pure () -> Int) -> Int = cb()
        fn caller(p: local ptr Box) -> Int {
            return takeValFn(fn [p] () = p.v)
        }
        fn main() {}
        """
        await assertCompileFails(localEscapeSrc) { err in
            guard case LilaCompileError.pointerError(code: .LP005, _) = err else {
                return XCTFail("Expected LP005 for local ptr closure passed by value, got \(err)")
            }
        }
    }
}
