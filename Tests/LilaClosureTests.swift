import XCTest
@testable import LilaCompiler

final class LilaClosureTests: LilaTestCase {
    private func assertOutput(
        _ source: String,
        expectedOutput: String,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmOut = try await LilaRunner.runAndCaptureOutput(source: source, strictness: strictness)
        XCTAssertEqual(vmOut, expectedOutput, file: file, line: line)
    }

    private func assertCompileFails(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line,
        validate: (Error) -> Void
    ) async {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source, strictness: strictness)
            XCTFail("Expected compile error for source:\n\(source)", file: file, line: line)
        } catch {
            validate(error)
        }
    }

    // MARK: - Positive Tests

    func testNonCapturingAndPureCopyableValueClosures() async throws {
        let source = """
        struct PairHolder {
            f: single const ptr @effects(Pure) (Int) -> Int
        }

        fn applyPure(val: Int, f: @effects(Pure) (Int) -> Int) -> Int {
            return f(val)
        }

        fn main() {
            // Non-capturing copyable plain function pointer
            let inc: @effects(Pure) (Int) -> Int := @effects(Pure) fn (x: Int) -> Int = x + 1
            let incCopy := inc
            println(inc(10))
            println(incCopy(20))

            // Standalone non-capturing Void block closure
            let noop := @effects(Contained) fn (x: Int) {
                let _ := x + 1
            }
            noop(5)

            // Copyable unboxed @effects(Pure) closure capturing value copies (unaffected by later mutation of outer var)
            var base := 100
            let addBase := @effects(Pure) fn [base] (x: Int) -> Int = x + base
            base := 999
            let h1 := PairHolder(f: @effects(Pure) fn [base] (x: Int) -> Int = x + base)
            println(addBase(5))
            println(h1.f(7))
            println(applyPure(3, @effects(Pure) fn (n: Int) -> Int = n * n))

            // Immediate call of an inline closure expression
            let direct := (@effects(Pure) fn [base] (n: Int) -> Int = base + n)(1)
            println(direct)
        }
        """
        try await assertOutput(source, expectedOutput: "11\n21\n105\n1006\n9\n1000\n")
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

            public fn makeFn(bias: Int) -> single const ptr @effects(Pure) (Int) -> Int {
                return @effects(Pure) fn [self.factor, bias] (x: Int) -> Int = x * self.factor + bias
            }

            public fn makeSelfFn() -> single const ptr @effects(Pure) (Int) -> Int {
                return @effects(Pure) fn [self] (x: Int) -> Int = x * self.factor
            }
        }

        fn main() {
            let cfg := Config(scale: 3, limits: Limits(minVal: 10, maxVal: 50))
            let shared: multiple const ptr Config := Config(scale: 4, limits: Limits(minVal: 0, maxVal: 20))

            let adjust := @effects(Pure) fn [cfg.scale, hi := cfg.limits.maxVal, shared] (v: Int) -> Int {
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
        try await assertOutput(source, expectedOutput: "40\n154\n22\n20\n")
    }

    func testStatefulSingleMutPtrAndPureOwnedSinglePtrClosures() async throws {
        let source = """
        struct AccumBox {
            total: Int
        }

        fn makeCounter(start: Int, step: Int) -> single const ptr @effects(Contained) () -> Int {
            let box: single mut ptr AccumBox := AccumBox(total: start)
            return @effects(Contained) fn [take box, step] () -> Int {
                box.total := box.total + step
                return box.total
            }
        }

        fn consumeAndRun(take f: single const ptr @effects(Contained) () -> Int) -> Int {
            return f() + f()
        }

        fn makeReader(val: Int) -> single const ptr @effects(Pure) () -> Int {
            let box: single const ptr AccumBox := AccumBox(total: val)
            return @effects(Pure) fn [take box] () -> Int = box.total * 2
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
            println(consumeAndRun(take v))

            // `@effects(Pure)` closure owning a `single const ptr` has type `single const ptr @effects(Pure) () -> Int`
            let reader := makeReader(21)
            println(reader())
        }
        """
        try await assertOutput(source, expectedOutput: "15\n20\n101\n210\n450\n42\n")
    }

    func testLocalClosuresInferenceAndStdCollections() async throws {
        let source = """
        open std.collections

        struct Stats {
            bonus: Int
        }

        fn applyBefore<T, U>(f: view @effects(Pure) (T) -> U, value: T) -> U {
            return f(value)
        }

        fn callLocalSideEffect<local? F: @effects(Contained) CallableMut(Int) -> Int>(value: Int, take f: F) -> Int {
            var fm := take f
            return fm(value)
        }

        fn useLocal(lp: view Stats, lm: view Stats, xs: Array<Int>) -> Int {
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

            // Block-bodied unboxed closure inferring return type and `@effects(Contained)`
            var box: single mut ptr Stats := Stats(bonus: 10)
            let res := callLocalSideEffect(5, fn [take box] (x) {
                box.bonus := box.bonus + x
                return box.bonus
            })
            println(res)
        }
        """
        try await assertOutput(source, expectedOutput: "8\n21\n15\n")
    }

    func testLocalClosureOwningSinglePtrAndLocalPtrCleanup() async throws {
        // Local closures (`view (...) -> R`) require `Copyable & NoDeinit` captures,
        // so combining `[take owned]` with a `view` capture is rejected.
        let source = """
        struct Payload {
            val: Int
        }

        fn callWithLocal(cb: view @effects(Contained) (Int) -> Int) -> Int {
            return cb(4) + cb(5)
        }

        fn runLocal(localRead: view Payload) -> Int {
            var owned: single mut ptr Payload := Payload(val: 1)
            return callWithLocal(fn [take owned, localRead] (x) {
                owned.val := owned.val + x + localRead.val
                return owned.val
            })
        }

        fn main() {
            let p := Payload(val: 10)
            println(runLocal(p))
        }
        """
        await assertCompileFails(source) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError(let msg) = typedErr.kind else {
                return XCTFail("Expected closureError for combining local capture with take, got \(err)")
            }
            XCTAssertTrue(msg.contains("local erased closures ('view (...) -> R') cannot use '[take"), "Expected v2 local erased closure [take] message, got: \(msg)")
        }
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
                @effects(Pure) fn helper(n: Int) -> Int = n * factorPlusZero(n)
                @effects(Pure) fn factorPlusZero(unused: Int) -> Int {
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
        try await assertOutput(source, expectedOutput: "11\n21\n31\n24\n123\n")
    }

    func testComptimeClosuresSupported() async throws {
        let source = """
        comptime fn applyTwice<F: @effects(Pure) Callable(Int) -> Int>(x: Int, f: F) -> Int {
            return f(f(x))
        }

        comptime fn buildAtComptime(k: Int) -> Int {
            let mul := @effects(Pure) fn [k] (n: Int) -> Int = n * k
            return applyTwice(3, mul)
        }

        comptime {
            let offset := 7
            let add := @effects(Pure) fn [offset] (v: Int) -> Int = v + offset
            if add(5) != 12 {
                compileError("comptime closure failed")
            }
        }

        fn main() {
            println(comptime buildAtComptime(2))
        }
        """
        try await assertOutput(source, expectedOutput: "12\n")
    }

    func testNestedNonCapturingFunctionWarningByStrictness() async throws {
        let source = """
        @effects(Pure)
        fn outer(x: Int) -> Int {
            @effects(Pure)
            fn nested(n: Int) -> Int = n + 1
            return nested(x)
        }

        fn main() {
            println(outer(4))
        }
        """

        let (begOut, begWarnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(source: source, strictness: .easy)
        XCTAssertEqual(begOut, "5\n")
        XCTAssertFalse(begWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })

        let (strictOut, strictWarnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(source: source, strictness: .moderate)
        XCTAssertEqual(strictOut, "5\n")
        XCTAssertTrue(strictWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })

        let (labOut, labWarnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(source: source, strictness: .laborious)
        XCTAssertEqual(labOut, "5\n")
        XCTAssertTrue(labWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })

        // No warning when placed in a function-level `where` clause
        let whereSource = """
        @effects(Pure)
        fn outer(x: Int) -> Int {
            return nested(x)
        }
        where
            @effects(Pure)
            fn nested(n: Int) -> Int = n + 1

        fn main() {
            println(outer(4))
        }
        """
        let (_, whereWarnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(source: whereSource, strictness: .laborious)
        XCTAssertFalse(whereWarnings.contains { $0.message.contains("[nestedNonCapturingFunction]") })
    }

    // MARK: - Negative / Rejection Tests

    func testEmptyCaptureListSyntaxError() async {
        let source = """
        fn main() {
            let f := @effects(Pure) fn [] (x: Int) -> Int = x + 1
        }
        """
        await assertCompileFails(source) { err in
            XCTAssertTrue(String(describing: err).contains("empty capture list"), "Expected empty capture list error, got \(err)")
        }
    }

    func testImplicitCaptureAndCapturedValueMutationRejected() async {
        let implicitVar = """
        fn foo(x: Int) -> @effects(Pure) (Int) -> Int {
            return @effects(Pure) fn (y: Int) -> Int = x + y
        }
        fn main() {}
        """
        await assertCompileFails(implicitVar) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        let mutateCapturedVar = """
        fn main() {
            var k := 10
            let f := @effects(Contained) fn [k] () -> Int {
                k := k + 1
                return k
            }
        }
        """
        await assertCompileFails(mutateCapturedVar) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError for mutating captured copy, got \(err)")
            }
        }

        let mutateCapturedPath = """
        struct Inner { v: Int }
        struct Outer { inner: Inner }
        fn main() {
            var o := Outer(inner: Inner(v: 1))
            let f := @effects(Contained) fn [o.inner] () -> Int {
                o.inner.v := 2
                return o.inner.v
            }
        }
        """
        await assertCompileFails(mutateCapturedPath) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError for mutating captured path, got \(err)")
            }
        }
    }

    func testTakesCapturedPointerInsideBodyRejected() async {
        // In v2, taking a captured single ptr inside an unboxed closure yields CallableOnce;
        // calling it without `take` (or twice) is rejected.
        let source = """
        struct Box { v: Int }
        @effects(Contained) fn takeBox(take b: single const ptr Box) -> Int = b.v
        fn main() {
            var b: single const ptr Box := Box(v: 7)
            let f := @effects(Contained) fn [take b] () -> Int {
                return takeBox(take b)
            }
            let _ := f()
        }
        """
        await assertCompileFails(source) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError for calling CallableOnce without take, got \(err)")
            }
        }
    }

    func testDisallowedCaptureCategoriesRejected() async {
        // 1. deinit struct whose deinit exceeds E_allowed rejected in single const ptr erased closure
        let deinitSrc = """
        struct Res {
            x: Int
            deinit {
                println(self.x)
            }
        }
        fn main() {
            var p: single mut ptr Res := Res(x: 1)
            let f: single const ptr @effects(Pure) () -> Int := @effects(Pure) fn [take p] () -> Int = p.x
        }
        """
        await assertCompileFails(deinitSrc) { err in
            guard let typedErr = err as? LilaCompileError else {
                return XCTFail("Expected LilaCompileError for deinit effect exceeding E_allowed, got \(err)")
            }
            switch typedErr.kind {
            case .closureError, .sideEffectNotPermitted, .pureViolation:
                break
            default:
                XCTFail("Expected closure/effect error for deinit exceeding E_allowed, got \(err)")
            }
        }

        // 2. synchronized object read inside @effects(Contained) closure rejected (requires Sync.Read)
        let syncSrc = """
        @effects(Contained)
        synchronized object SyncBox {
            isolated var x: Int := 0
            public fn read() -> Int = self.x
        }
        fn main() {
            let s := SyncBox()
            let f := @effects(Contained) fn [s] () -> Int = s.read()
        }
        """
        await assertCompileFails(syncSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted = typedErr.kind else {
                return XCTFail("Expected sideEffectNotPermitted for Sync.Read under @effects(Contained), got \(err)")
            }
        }

        // 3. capturing closure cannot be returned as plain function pointer
        let isoSrc = """
        object Holder {
            isolated var val: Int := 1
            public fn bad() -> @effects(Pure) () -> Int {
                return @effects(Pure) fn [self.val] () -> Int = self.val
            }
        }
        fn main() {}
        """
        await assertCompileFails(isoSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError for capturing closure converted to plain fn ptr, got \(err)")
            }
        }

        // 4. multiple mut ptr capture rejected (multiple mut ptr removed in V2)
        let multMutSrc = """
        struct Box { v: Int }
        fn main() {
            var p: multiple mut ptr Box := Box(v: 1)
            let f := @effects(Contained) fn [p] () -> Int = p.v
        }
        """
        await assertCompileFails(multMutSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .pointerError = typedErr.kind else {
                return XCTFail("Expected pointerError for multiple mut ptr, got \(err)")
            }
        }

        // 5. mut borrow capture
        let localMutSrc = """
        struct Box { v: Int }
        fn useIt(p: mut Box, cb: view @effects(Contained) () -> Int) -> Int = cb()
        fn main() {
            var b := Box(v: 1)
            let _ := useIt(mut b, fn [p] () = 0)
        }
        """
        await assertCompileFails(localMutSrc) { err in
            _ = err
        }
        let localMutSrc2 = """
        struct Box { v: Int }
        fn takeLocal(p: view @effects(Contained) () -> Int) -> Int = p()
        fn caller(p: mut Box) -> Int {
            return takeLocal(fn [p] () = p.v)
        }
        fn main() {}
        """
        await assertCompileFails(localMutSrc2) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError for mut borrow capture, got \(err)")
            }
        }

        // 6. bare non-copyable composite
        let nonCopyableSrc = """
        struct Box { v: Int }
        struct Wrapper { inner: single const ptr Box }
        fn main() {
            let w := Wrapper(inner: Box(v: 3))
            let f := @effects(Pure) fn [w] () -> Int = w.inner.v
        }
        """
        await assertCompileFails(nonCopyableSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .pointerError = typedErr.kind else {
                return XCTFail("Expected pointerError for bare non-copyable composite capture, got \(err)")
            }
        }
    }

    func testEffectViolationsStandaloneRulesAndInvocationRejection() async throws {
        // Standalone unannotated closure defaults to Outside (allowed)
        let unannotatedOk = """
        fn main() {
            let f := fn (x: Int) -> Int = x + 1
            println(f(5))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: unannotatedOk), "6\n")

        // Standalone single-expr closure missing `-> ReturnType`
        let noRetSrc = """
        fn main() {
            let f := @effects(Pure) fn (x: Int) = x + 1
        }
        """
        await assertCompileFails(noRetSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        // `@effects(IO.Console)` is allowed on v1 closures; `@effects(Globals)` / `Globals.Read` / `Globals.Write` are disallowed
        let ioOkSrc = """
        @effects(IO.Console, Blocking)
        fn main() {
            let f := @effects(IO.Console, Blocking) fn () {
                println(1)
            }
            f()
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: ioOkSrc), "1\n")

        // In v2, explicit @effects(Globals*) opt-in on unboxed closures is permitted;
        // unannotated closures still forbid Globals by default.
        let globalsDefaultErrSrc = """
        var g: Int := 0
        fn main() {
            let f := fn () -> Int = g
            let _ := f()
        }
        """
        await assertCompileFails(globalsDefaultErrSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted = typedErr.kind else {
                return XCTFail("Expected sideEffectNotPermitted for unannotated closure reading global, got \(err)")
            }
        }

        // Mutating `single mut ptr` inside `@effects(Pure)` closure rejected
        let pureMutSrc = """
        struct Box { v: Int }
        fn main() {
            let b: single mut ptr Box := Box(v: 1)
            let f := @effects(Pure) fn [take b] () -> Int {
                b.v := 2
                return b.v
            }
        }
        """
        await assertCompileFails(pureMutSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .pureViolation = typedErr.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // Reassigning a `let`-bound stateful closure rejected
        let letReassignSrc = """
        struct Box { v: Int }
        fn main() {
            let b: single mut ptr Box := Box(v: 1)
            let f: single const ptr @effects(Contained) () -> Int := @effects(Contained) fn [take b] () -> Int {
                b.v := b.v + 1
                return b.v
            }
            let b2: single mut ptr Box := Box(v: 2)
            f := @effects(Contained) fn [take b2] () -> Int {
                b2.v := b2.v + 1
                return b2.v
            }
        }
        """
        await assertCompileFails(letReassignSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .cannotAssignToImmutableVariable("f") = typedErr.kind else {
                return XCTFail("Expected cannotAssignToImmutableVariable, got \(err)")
            }
        }

        // Statement-level `where` `[take]` prevents using moved var in same statement
        let stmtWhereMoveSrc = """
        struct Box { v: Int }
        fn pair(a: Int, take b: single mut ptr Box) -> Int = a + b.v
        fn main() {
            let b: single mut ptr Box := Box(v: 5)
            let _ := pair(f(), take b)
            where @effects(Contained) fn f [take b] () -> Int = b.v
        }
        """
        await assertCompileFails(stmtWhereMoveSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .pointerError = typedErr.kind else {
                return XCTFail("Expected pointerError for same-statement use after stmt-where take, got \(err)")
            }
        }

        // In v2, `invocation` supports Callable closures and executes via `execute`
        let invOkSrc = """
        fn main() {
            let f := @effects(Pure) fn (x: Int) -> Int = x + 1
            let job := invocation f(41)
            println(execute(take job))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: invOkSrc), "42\n")

        // Escaping `view` closure passed to plain function pointer parameter rejected
        let localEscapeSrc = """
        struct Box { v: Int }
        fn takeValFn(cb: @effects(Pure) () -> Int) -> Int = cb()
        fn caller(p: view Box) -> Int {
            return takeValFn(fn [p] () = p.v)
        }
        fn main() {}
        """
        await assertCompileFails(localEscapeSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .closureError = typedErr.kind else {
                return XCTFail("Expected closureError for capturing closure passed to plain fn ptr, got \(err)")
            }
        }

        // Unannotated local closure inside `withSlice` can perform `println(...)` under Outside default
        let withSlicePrintSrc = """
        fn main() {
            let nums := [1, 2, 3]
            nums.withSlice(0, 2, fn (s) {
                println(s.count())
            })
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: withSlicePrintSrc), "2\n")

        // `@effects(Pure)` function cannot call unannotated helper (now defaults to Outside)
        let pureCallsUnannotatedSrc = """
        fn helper(x: Int) -> Int = x + 1
        @effects(Pure) fn f(x: Int) -> Int = helper(x)
        fn main() {}
        """
        await assertCompileFails(pureCallsUnannotatedSrc) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .pureViolation = typedErr.kind else {
                return XCTFail("Expected pureViolation when @effects(Pure) calls unannotated helper, got \(err)")
            }
        }
    }
}
