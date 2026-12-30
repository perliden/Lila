import XCTest
@testable import LilaCompiler

final class LilaUnboxedClosuresAndCallableTests: LilaTestCase {
    private func runVM(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (stdout: String, warnings: [LilaCompileWarning]) {
        let res = try await LilaRunner.runAndCaptureIOWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            strictness: strictness
        )
        return (res.stdout, res.warnings)
    }

    private func assertMatchesVM(
        _ source: String,
        expectedOutput: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmIO = try await LilaRunner.runAndCaptureIO(source: source, strictness: strictness)
        if let expectedOutput {
            XCTAssertEqual(vmIO.stdout, expectedOutput, "VM stdout mismatch", file: file, line: line)
        }
        let cResult = try LilaCBackend.compileAndRun(source: source, strictness: strictness)
        XCTAssertEqual(cResult.exitCode, 0, "C binary exited non-zero.\nstderr:\n\(cResult.stderr)\nstdout:\n\(cResult.stdout)", file: file, line: line)
        XCTAssertEqual(cResult.stdout, vmIO.stdout, "stdout mismatch between C backend and LilaVM", file: file, line: line)
        XCTAssertEqual(cResult.stderr, vmIO.stderr, "stderr mismatch between C backend and LilaVM", file: file, line: line)
    }

    private func assertCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        expectedLine: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        do {
            try LilaRunner.checkOnly(
                files: [LilaSourceFile(name: "main.lila", source: source)],
                strictness: strictness
            )
            XCTFail("Expected compile error for source:\n\(source)", file: file, line: line)
        } catch let err as LilaCompileError {
            if let expectedLine {
                XCTAssertEqual(err.span?.line, expectedLine, "Expected error on line \(expectedLine), got \(err.span?.line.description ?? "nil") for: \(err)", file: file, line: line)
            }
            check(err)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Positive: Parallel Layer 2 & Pipe Inline Captures

    func testParallelLayer2AndPipeInlineFrozenCapturesVMAndC() async throws {
        let source = """
        open std.parallel { map, mapChunks, forEachChunkMut, forEachMut, foldChunks }
        open std.parallel.pipe as pipe
        open std.convert { intToString }

        struct ScaleCfg {
            mul: Int
            bias: Int
        }

        @effects(Pure)
        fn parsePlusOne(x: Int) -> Int = x + 1

        @effects(Pure)
        fn addInt(a: Int, b: Int) -> Int = a + b

        fn main() {
            let cfg := ScaleCfg(mul: 3, bias: 2)
            let tbl: multiple const ptr ScaleCfg := ScaleCfg(mul: 2, bias: 10)
            let xs: Array<Int> := [1, 2, 3, 4, 5, 6]

            let mapped := map(xs.asSlice(), fn [cfg] (x) = (Int(x) * cfg.mul) + cfg.bias, parts: 2)
            var s1 := 0
            for v in mapped { s1 := s1 + v }
            println(s1)

            let chunkSums := mapChunks(xs.asSlice(), fn [tbl] (chunk) {
                var t := 0
                for view v in chunk { t := t + (v * tbl.mul) + tbl.bias }
                return t
            }, parts: 2)
            var s2 := 0
            for v in chunkSums { s2 := s2 + v }
            println(s2)

            let folded := foldChunks(
                xs.asSlice(),
                initial: 0,
                mapChunk: fn [tbl] (chunk) {
                    var t := 0
                    for view v in chunk { t := t + v + tbl.bias }
                    return t
                },
                combine: addInt,
                parts: 2
            )
            println(folded)

            var ys: Array<Int> := [1, 2, 3, 4]
            let factor := 10
            {
                var ms := ys.asMutSlice()
                forEachMut(mut ms, fn [factor] (x: mut Int) { x := x * factor }, parts: 2)
            }
            {
                var ms2 := ys.asMutSlice()
                forEachChunkMut(mut ms2, fn [cfg] (chunk) {
                    for mut v in chunk { v := v + cfg.bias }
                }, parts: 2)
            }
            var s3 := 0
            for v in ys { s3 := s3 + v }
            println(s3)

            var nums: single mut ptr Array<Int> := Array<Int>()
            for i in 1..7 { nums.add(i) }
            let out := take nums
                |> pipe.from(buffer: 4, batchSize: 2)
                |> pipe.stage(parsePlusOne, workers: 2, ordered: true)
                |> pipe.stage(fn [cfg] (x) = x * cfg.mul, workers: 2, ordered: true)
                |> pipe.filterMap(fn [cfg] (x) -> Optional<Int> {
                    if x > cfg.bias * 4 { return Some(x) }
                    return None
                }, workers: 2, ordered: true)
                |> pipe.flatMap(fn [tbl] (x) -> single mut ptr Array<Int> {
                    var arr: single mut ptr Array<Int> := Array<Int>()
                    arr.add(x)
                    arr.add(x + tbl.bias)
                    return take arr
                }, workers: 2, ordered: true)
                |> pipe.collect()
            var s4 := 0
            var i := 0
            while i < out.count() {
                s4 := s4 + out.get(i)
                i := i + 1
            }
            println(s4)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "75\n102\n81\n108\n258\n")
    }

    func testPipeStageIOAndForEachWithLocalAndOwnedCaptures() async throws {
        let source = """
        open std.parallel.pipe as pipe
        open std.convert { intToString }

        struct Cfg {
            tag: String
            add: Int
        }

        struct Sink {
            total: Int
            deinit {
                println("sink-drop:" ++ intToString(self.total))
            }
        }

        @effects(IO.Console)
        fn fetch(x: Int, cfg: Cfg) -> Int {
            return x + cfg.add
        }

        fn main() {
            let cfg := Cfg(tag: "w", add: 5)
            var a: single mut ptr Array<Int> := Array<Int>()
            for i in 1..5 { a.add(i) }
            let enriched := take a
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stageIO(fn [cfg] (x) = fetch(x, cfg), workers: 2, ordered: true)
                |> pipe.collect()
            var sum := 0
            var idx := 0
            while idx < enriched.count() {
                sum := sum + enriched.get(idx)
                idx := idx + 1
            }
            println(sum)

            // pipe.forEach with local view capture
            let bias := 100
            let biasView: view Int := bias
            var b: single mut ptr Array<Int> := Array<Int>()
            b.add(1)
            b.add(2)
            take b
                |> pipe.from()
                |> pipe.forEach(fn [biasView] (x) {
                    println(x + Int(biasView))
                })

            // pipe.forEach with owned [take sinkHandle] capture (single mut ptr is read-only inside fn __call, so verify ownership drop)
            var c: single mut ptr Array<Int> := Array<Int>()
            c.add(7)
            let sinkHandle: single mut ptr Sink := Sink(total: 42)
            take c
                |> pipe.from()
                |> pipe.forEach(fn [take sinkHandle] (x) {
                    println(x + sinkHandle.total)
                })
        }
        """
        try await assertMatchesVM(source, expectedOutput: "40\n101\n102\n49\nsink-drop:42\n")
    }

    // MARK: - Positive: Generic Callable(take P), Typespec Alias & Effect-Agnostic Helpers

    func testGenericCallableTakeCompatibilityAndTypespecAlias() async throws {
        let source = """
        isolated object Graph {
            let score: Int
            public fn init(score: Int) { self.score := score }
            @effects(Pure)
            public fn value() -> Int = self.score
        }

        typespec Mapper<In, Out> = @effects(Contained) Callable(take In) -> Out & Frozen

        fn applyMap<In, Out, F: Mapper<In, Out>>(take x: In, f: F) -> Out = f(take x)

        @effects(Pure)
        fn callPure<T, R, F: Callable(T) -> R>(x: T, f: F) -> R = f(x)

        @effects(IO.Console)
        fn callIO<T, R, F: Callable(T) -> R>(x: T, f: F) -> R = f(x)

        @effects(Pure)
        fn double(x: Int) -> Int = x * 2

        @effects(Contained)
        fn consumeGraph(take g: Graph) -> Int = g.value() + 1

        @effects(Pure)
        fn pureCaller() -> Int = callPure(5, fn (x: Int) -> Int = x + 3)

        @effects(IO.Console)
        fn ioCaller() -> Int = callIO(5, fn (x: Int) -> Int {
            println("io-call")
            return x + 4
        })

        fn main() {
            println(applyMap(21, double))
            let g := Graph(score: 99)
            println(applyMap(take g, consumeGraph))
            println(pureCaller())
            println(ioCaller())
        }
        """
        try await assertMatchesVM(source, expectedOutput: "42\n100\n8\nio-call\n9\n")
    }

    // MARK: - Positive: Generalized [take x] Captures, Reverse Drop & Thread Launch

    func testGeneralizedTakeCapturesReverseDropAndThreadLaunch() async throws {
        let source = """
        open std.convert { intToString }

        struct Res {
            id: Int
            deinit {
                println("drop-res:" ++ intToString(self.id))
            }
        }

        isolated object BoxIso {
            let v: Int
            public fn init(v: Int) { self.v := v }
            @effects(Pure)
            public fn read() -> Int = self.v
        }

        fn apply<F: @effects(Contained) Callable(Int) -> Int>(take f: F, x: Int) -> Int = f(x)

        fn main() {
            // Reverse capture drop order: r1 then r2 => drop r2 then r1
            {
                let r1 := Res(id: 1)
                let r2 := Res(id: 2)
                let f := fn [take r1, take r2] (x: Int) -> Int = x + r1.id + r2.id
                println(f(10))
            }

            // Destructive Optional<Res> capture
            var maybe: Optional<Res> := Some(Res(id: 3))
            {
                let g := fn [take maybe] () -> Int = 50
                println(g())
            }
            match maybe {
                Some(_) => { println("unexpected") }
                None => { println("empty") }
            }

            // Isolated object capture + thread transfer
            let iso := BoxIso(v: 7)
            let threadFn := fn [take iso] (x: Int) -> Int = x + iso.read()
            let h := std.threads.launch(invocation apply(take threadFn, 35))
            println(std.threads.join(take h))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "13\ndrop-res:2\ndrop-res:1\n50\ndrop-res:3\nempty\n42\n")
    }

    // MARK: - Positive: Minimal Effect Inference, Self-Recursion, Strictness & Explicit Globals Opt-In

    func testMinimalEffectInferenceSelfRecursionStrictnessAndGlobalsOptIn() async throws {
        let source = """
        @strictness(laborious)

        var counter: Int := 10

        @effects(Pure)
        fn runPureWith<F: Callable(Int) -> Int>(x: Int, f: F) -> Int = f(x)

        @effects(IO.Console)
        fn runWith<F: Callable(Int) -> Int>(x: Int, f: F) -> Int = f(x)

        @effects(Globals.Read)
        fn runGlobalRead<F: Callable(Int) -> Int>(x: Int, f: F) -> Int = f(x)

        @effects(Globals)
        fn runGlobalUnit<F: Callable() -> Void>(f: F) { f() }

        @effects(Pure)
        fn runPure(x: Int) -> Int {
            let addOne := fn (n: Int) -> Int = n + 1
            return runPureWith(x, addOne)
        }

        @effects(Contained)
        fn runContained(x: mut Int) {
            let inc := fn (target: mut Int) { target := target + 1 }
            inc(mut x)
        }

        @effects(Globals)
        fn runGlobals() -> Int {
            let readG := @effects(Globals.Read) fn (x: Int) -> Int = x + counter
            let bumpG := @effects(Globals) fn () -> Void { counter := counter + 5 }
            runGlobalUnit(bumpG)
            return runGlobalRead(1, readG)
        }

        @effects(IO.Console, Globals)
        fn main() {
            println(runPure(4))
            var n := 9
            runContained(mut n)
            println(n)
            println(runGlobals())

            let base := 1
            fn fact [base] (k: Int) -> Int {
                if k <= 1 { return base }
                return k * fact(k - 1)
            }
            println(fact(5))

            let loud := fn (x: Int) -> Int {
                println("loud")
                return x * 2
            }
            println(runWith(6, loud))
        }
        """
        let res = try await runVM(source, strictness: .laborious)
        XCTAssertEqual(res.stdout, "5\n10\n16\n120\nloud\n12\n")
        let closureEffWarnings = res.warnings.filter {
            $0.message.contains("missingEffects") || $0.message.contains("broadEffects")
        }
        XCTAssertTrue(closureEffWarnings.isEmpty, "Unexpected side-effect warnings: \(closureEffWarnings)")
    }

    // MARK: - Positive: Reflection Contract & Backward Compatibility

    func testReflectContractAndBackwardCompatibility() async throws {
        let source = """
        struct DropRes {
            id: Int
            deinit {}
        }

        @effects(Pure)
        fn add(a: Int, b: Int) -> Int = a + b

        @effects(Pure)
        fn sub(a: Int, b: Int) -> Int = a - b

        comptime fn evalUnboxed(k: Int) -> Int {
            let f := fn [k] (x: Int) -> Int = x * k
            return f(6)
        }

        fn applyGeneric<F: @effects(Pure) Callable(Int) -> Int>(x: Int, f: F) -> Int = f(x)

        fn checkFnItem<F>(f: F) {
            comptime {
                if reflect.kind(F) != "functionItem" or not reflect.isUnboxedCallable(F) or reflect.isStruct(F) or reflect.isFunction(F) {
                    compileError("fn item reflect mismatch")
                }
                if reflect.fields(F).count() != 0 or not reflect.isPure(F) or not reflect.isFrozen(F) or not reflect.isCopyable(F) or not reflect.isNoDeinit(F) {
                    compileError("fn item capabilities mismatch")
                }
            }
        }

        fn checkPureClos<F>(f: F) {
            comptime {
                if reflect.kind(F) != "closure" or not reflect.isUnboxedCallable(F) or reflect.isStruct(F) or reflect.isFunction(F) {
                    compileError("closure reflect mismatch")
                }
                if reflect.fields(F).count() != 1 or not reflect.isPure(F) or not reflect.isFrozen(F) or not reflect.isEscapable(F) or not reflect.isCopyable(F) or not reflect.isNoDeinit(F) {
                    compileError("pureClos capabilities mismatch")
                }
            }
        }

        fn checkIOClos<F>(f: F) {
            comptime {
                if reflect.isFrozen(F) or reflect.isPure(F) or not reflect.hasSideEffect(F, ReflectSideEffect.IOConsole) {
                    compileError("ioClos effects/frozen mismatch")
                }
            }
        }

        fn checkOwnedClos<F>(take f: F) {
            comptime {
                if reflect.isCopyable(F) or reflect.isNoDeinit(F) or not reflect.hasDeinit(F) or reflect.isFrozen(F) {
                    compileError("ownedClos capabilities mismatch")
                }
                if reflect.deinitSideEffects(F).count() == 0 or reflect.deinitSideEffects(F)[0] != ReflectSideEffect.Pure {
                    compileError("deinitSideEffects shallow Pure mismatch")
                }
            }
        }

        fn checkLocalClos<local? F>(f: F) {
            comptime {
                if reflect.isEscapable(F) or not reflect.isLocal(F) or reflect.isFrozen(F) {
                    compileError("localClos capabilities mismatch")
                }
                if not reflect.isFrozen(@effects(Pure) (Int) -> Int) {
                    compileError("pure plain function pointer must be Frozen in v2")
                }
                if reflect.isFrozen(single const ptr @effects(Pure) (Int) -> Int) {
                    compileError("boxed erased closure must not be Frozen in v2")
                }
            }
        }

        fn main() {
            let k := 5
            let pureClos := fn [k] (x: Int) -> Int = x + k
            let ioClos := fn (x: Int) -> Int {
                println(x)
                return x
            }
            let r := DropRes(id: 1)
            let ownedClos := fn [take r] (x: Int) -> Int = x + r.id
            let v: view Int := k
            let localClos := fn [v] (x: Int) -> Int = x + Int(v)

            checkFnItem(add)
            checkPureClos(pureClos)
            checkIOClos(ioClos)
            checkOwnedClos(take ownedClos)
            checkLocalClos(localClos)

            // Backward compatibility: Array<(Int) -> Int> and [add, sub] unification
            let ops := [add, sub]
            println(ops[0](10, 3))
            println(ops[1](10, 3))

            // Explicit erased array
            let erasedOps: Array<@effects(Pure) (Int, Int) -> Int> := [add, sub]
            println(erasedOps[0](2, 4))

            // withSlice backward compatibility
            let nums: Array<Int> := [10, 20, 30, 40]
            let t := 5
            println(nums.withSlice(0, 3, fn [t] (w) = w[0] + w[2] + t))

            // Comptime evaluation of unboxed closure
            println(comptime evalUnboxed(7))
            println(applyGeneric(4, fn [k] (x) = x + k))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "13\n7\n6\n45\n42\n9\n")
    }

    // MARK: - Negative: Concurrency Loophole, Globals Ban, Capture Bans & Language Rules

    func testErasedFunctionRejectedAcrossConcurrencyBoundaries() async {
        // 1. Frozen bound rejects boxed erased closure (single const ptr)
        await assertCompileError("""
        fn reqFrozen<T: Frozen>(x: T) {}
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            reqFrozen(f)
        }
        """) { err in
            guard case .constraintNotSatisfied(_, "Frozen", "T") = err.kind else {
                return XCTFail("Expected constraintNotSatisfied(Frozen, T), got \(err)")
            }
        }

        // 2. multiple const ptr rejects boxed erased closure
        await assertCompileError("""
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            let _shared: multiple const ptr (single const ptr @effects(Pure) (Int) -> Int) := f
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // 3. std.threads.launch rejects capturing boxed erased closure
        await assertCompileError("""
        @effects(Contained) fn callFn(take f: single const ptr @effects(Pure) (Int) -> Int) -> Int = f(1)
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            let _ := std.threads.launch(invocation callFn(take f))
        }
        """) { err in
            guard case .comptimeError(let msg) = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
            XCTAssertTrue(msg.contains("erased closure") || msg.contains("erased function type") || msg.contains("not transferable"), "Unexpected message: \(msg)")
        }

        // 4. std.parallel.offload rejects capturing boxed erased closure
        await assertCompileError("""
        open std.parallel { offload }
        @effects(Contained) fn callFn(take f: single const ptr @effects(Pure) (Int) -> Int) -> Int = f(1)
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            let _ := offload(invocation callFn(take f))
        }
        """) { err in
            guard case .comptimeError(let msg) = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
            XCTAssertTrue(msg.contains("erased closure") || msg.contains("erased function type") || msg.contains("not transferable"), "Unexpected message: \(msg)")
        }
    }

    func testDefaultGlobalsBanAndAmbientBoundaryRejections() async {
        // Unannotated closure reading mutable global rejected
        await assertCompileError("""
        var g: Int := 1
        fn main() {
            let f := fn (x: Int) -> Int = x + g
            println(f(1))
        }
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }

        // Unannotated closure writing mutable global rejected
        await assertCompileError("""
        var g: Int := 1
        fn main() {
            let f := fn (x: Int) { g := x }
            f(2)
        }
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }

        // Explicitly @effects(Globals.Read) closure rejected in std.threads.launch
        await assertCompileError("""
        var g: Int := 1
        @effects(Globals.Read)
        fn apply<F: Callable(Int) -> Int>(take f: F) -> Int = f(1)
        fn main() {
            let f := @effects(Globals.Read) fn (x: Int) -> Int = x + g
            let _ := std.threads.launch(invocation apply(take f))
        }
        """) { err in
            guard case .constraintNotSatisfied(_, _, "F") = err.kind else {
                return XCTFail("Expected constraintNotSatisfied on F for Globals Invocation, got \(err)")
            }
        }

        // Explicitly @effects(Globals.Read) closure rejected in pipe.stageIO
        await assertCompileError("""
        open std.parallel.pipe as pipe
        var g: Int := 1
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stageIO(@effects(Globals.Read) fn (x: Int) -> Int = x + g) |> pipe.collect()
        }
        """) { err in
            guard case .constraintNotSatisfied(_, _, "F") = err.kind else {
                return XCTFail("Expected constraintNotSatisfied on F, got \(err)")
            }
        }

        // Ambient IO closure rejected in std.parallel.offload
        await assertCompileError("""
        open std.parallel { offload }
        @effects(IO.Console)
        fn apply<F: Callable(Int) -> Int>(take f: F) -> Int = f(1)
        fn main() {
            let f := @effects(IO.Console) fn (x: Int) -> Int { println(x); return x }
            let _ := offload(invocation apply(take f))
        }
        """) { err in
            guard case .constraintNotSatisfied(_, _, "F") = err.kind else {
                return XCTFail("Expected constraintNotSatisfied on F for IO.Console Invocation, got \(err)")
            }
        }
    }

    func testDisallowedCapturesAndBodyMutationsRejected() async {
        // Bare mut T capture rejected
        await assertCompileError("""
        fn main() {
            var x := 1
            let m: mut Int := mut x
            let f := fn [m] () -> Int = Int(m)
        }
        """) { err in
            guard case .closureError(let msg) = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
            XCTAssertTrue(msg.contains("mut"), "Unexpected message: \(msg)")
        }

        // [take localMutSlice] rejected
        await assertCompileError("""
        fn main() {
            var xs: Array<Int> := [1, 2, 3]
            var ms := xs.asMutSlice()
            let f := fn [take ms] () -> Int = ms.count()
        }
        """) { err in
            guard case .closureError = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        // sync mut ptr capture rejected in erased closure context
        await assertCompileError("""
        synchronized object SyncBox {
            var x: Int := 0
            public fn read() -> Int = self.x
        }
        fn main() {
            let s := SyncBox()
            let f: single const ptr @effects(Sync.Read) () -> Int := @effects(Sync.Read) fn [s] () -> Int = s.read()
        }
        """) { err in
            guard case .closureError = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        // Non-link isolated field capture rejected
        await assertCompileError("""
        struct Payload { v: Int }
        object Holder {
            isolated var p: single mut ptr Payload
            public fn init(v: Int) { self.p := Payload(v: v) }
            public fn bad() -> Int {
                let f := fn [self.p] () -> Int = 1
                return f()
            }
        }
        fn main() {}
        """) { err in
            guard case .isolationError = err.kind else {
                return XCTFail("Expected isolationError, got \(err)")
            }
        }

        // Mutating captured single mut ptr inside closure body yields CallableMut; calling via let is rejected
        await assertCompileError("""
        struct Box { n: Int }
        fn main() {
            var b: single mut ptr Box := Box(n: 1)
            let f := fn [take b] () -> Int {
                b.n := 2
                return b.n
            }
            let _ := f()
        }
        """) { err in
            guard case .closureError(let msg) = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
            XCTAssertTrue(msg.contains("mut") || msg.contains("var") || msg.contains("CallableMut"), "Unexpected message: \(msg)")
        }

        // [take x] inside Level 1 Pure-Read Condition rejected
        await assertCompileError("""
        struct Box { n: Int }
        fn main() {
            var b: single mut ptr Box := Box(n: 1)
            if (fn [take b] () -> Int = b.n)() == 1 {
                println("ok")
            }
        }
        """) { err in
            guard case .pureReadConditionViolation(let msg) = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
            XCTAssertTrue(msg.contains("take"), "Unexpected message: \(msg)")
        }
    }

    func testCallableDeclarationAndUnboxedValueRestrictionsRejected() async {
        // !Escapable return type on Callable rejected
        await assertCompileError("""
        fn bad<F: Callable(view Array<Int>) -> local Slice<Int>>(f: F) {}
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Concrete Callable(take Int) -> Int rejected at declaration time
        await assertCompileError("""
        fn bad<F: Callable(take Int) -> Int>(f: F) {}
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // implements Callable rejected
        await assertCompileError("""
        struct S implements Callable(Int) -> Int {}
        fn main() {}
        """) { err in
            guard case .cannotImplementSealedTypespec(typespec: "Callable", _) = err.kind else {
                return XCTFail("Expected cannotImplementSealedTypespec(Callable, ...), got \(err)")
            }
        }

        // Callable inside | union rejected
        await assertCompileError("""
        typespec Bad = Callable(Int) -> Int | Copyable
        fn main() {}
        """) { err in
            guard case .invalidAnnotation(let msg) = err.kind else {
                return XCTFail("Expected invalidAnnotation, got \(err)")
            }
            XCTAssertTrue(msg.contains("typespec union"), "Unexpected message: \(msg)")
        }

        // Conflicting Callable intersection rejected
        await assertCompileError("""
        typespec Conflict = Callable(Int) -> Int & Callable(String) -> Int
        fn main() {}
        """) { err in
            guard case .conflictingConformance(_, "Callable", _) = err.kind else {
                return XCTFail("Expected conflictingConformance for Callable, got \(err)")
            }
        }

        // Direct f.__call(...) rejected
        await assertCompileError("""
        fn main() {
            let k := 2
            let f := fn [k] (x: Int) -> Int = x + k
            println(f.__call(3))
        }
        """) { err in
            guard case .undefinedMember = err.kind else {
                return XCTFail("Expected undefinedMember, got \(err)")
            }
        }

        // Silent coercion of capturing unboxed closure variable to erased type rejected
        await assertCompileError("""
        fn main() {
            let k := 2
            let f := fn [k] (x: Int) -> Int = x + k
            let erased: (Int) -> Int := f
        }
        """) { err in
            guard case .closureError(let msg) = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
            XCTAssertTrue(msg.contains("cannot be converted to plain function pointer"), "Unexpected message: \(msg)")
        }

        // Reassigning unannotated var g := fn ... to different closure rejected
        await assertCompileError("""
        fn main() {
            var g := fn (x: Int) -> Int = x + 1
            g := fn (x: Int) -> Int = x + 2
        }
        """) { err in
            guard case .typeMismatch = err.kind else {
                return XCTFail("Expected typeMismatch, got \(err)")
            }
        }

        // println(f) and f == g rejected
        await assertCompileError("""
        fn main() {
            let f := fn (x: Int) -> Int = x + 1
            println(f)
        }
        """) { err in
            guard case .typeMismatch(expected: "printable value", _) = err.kind else {
                return XCTFail("Expected printable value typeMismatch, got \(err)")
            }
        }

        await assertCompileError("""
        fn main() {
            let f := fn (x: Int) -> Int = x + 1
            let g := fn (x: Int) -> Int = x + 1
            println(f == g)
        }
        """) { err in
            guard case .typeMismatch(expected: "comparable value (function equality is not supported)", _) = err.kind else {
                return XCTFail("Expected function equality typeMismatch, got \(err)")
            }
        }
    }
}
