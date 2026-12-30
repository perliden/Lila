import XCTest
@testable import LilaCompiler

final class LilaStructuralSyncFieldsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        matching check: (LilaCompileError) -> Bool
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            XCTAssertTrue(check(compileError), "Unexpected compile error: \(compileError)", file: file, line: line)
            XCTAssertNotNil(compileError.span, "Expected source span", file: file, line: line)
        }
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertCompileError(source, file: file, line: line) { _ in true }
    }

    private var metricsPrelude: String { """
    @effects(Contained)
    synchronized object Metrics {
        isolated var count: Int := 0
        public let limit: Int
        public fn init() {
            self.limit := 10
            self.count := 0
        }
        public mutating fn increment() { self.count := self.count + 1 }
        public fn get() -> Int = self.count
    }
    """ + "\n"
    }

    func testStructAndUnionHoldSyncWithValueCopyAndVMCPARITY() async throws {
        let source = metricsPrelude + """
        struct AppContext {
            metrics: sync mut ptr Metrics
            env: String
        }
        struct Box<T> { item: T }
        union Sink = | Disabled | Live(metrics: sync mut ptr Metrics) {
            public fn isLive() -> Bool {
                match self {
                    Disabled => return false
                    Live(_) => return true
                }
            }
            public operator ==(a: Sink, b: Sink) -> Bool {
                match a {
                    Disabled => {
                        match b {
                            Disabled => return true
                            Live(_) => return false
                        }
                    }
                    Live(_) => return false
                }
            }
        }
        @effects(Sync.Write, Sync.Read, IO.Console)
        fn recordHit(ctx: AppContext) {
            ctx.metrics.increment()
        }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            ctx.metrics.increment()
            recordHit(ctx)
            let copy := ctx
            copy.metrics.increment()
            println(ctx.metrics.get())
            let boxed := Box(item: ctx)
            println(boxed.item.metrics.get())
            let arr: Array<AppContext> := [ctx, copy]
            for item in arr {
                item.metrics.increment()
            }
            println(ctx.metrics.get())
            println(arr.count())
            let sink: Sink := Live(metrics: ctx.metrics)
            println(sink.isLive())
            println(sink == sink)
            let disabled: Sink := Sink.Disabled
            println(Disabled == disabled)
            println(disabled.isLive())
        }
        """
        let expected = "3\n3\n5\n2\ntrue\nfalse\ntrue\nfalse\n"
        try await assertEqualAsync(try await run(source), expected)
        let cResult = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(cResult.exitCode, 0, cResult.stderr)
        XCTAssertEqual(cResult.stdout, expected)
    }

    func testParameterPassingInferenceOwnershipAndExpectedDowngrade() async throws {
        let validRun = metricsPrelude + """
        struct AppContext {
            metrics: sync mut ptr Metrics
            cache: sync const ptr Metrics
            env: String
        }
        @effects(Contained)
        fn id<T>(x: T) -> T = x
        @effects(Contained)
        fn takeId<T>(take x: T) -> T = x
        @effects(Sync.Write, Sync.Read, IO.Console)
        fn main() {
            let m: sync mut ptr Metrics := Metrics()
            let ctx := AppContext(metrics: m, cache: m, env: "a")
            let a := id(ctx)
            let b := takeId(ctx)
            ctx.metrics.increment()
            a.metrics.increment()
            b.metrics.increment()
            println(ctx.metrics.get())
            var ctx2 := AppContext(metrics: m, cache: m, env: "b")
            ctx2.cache := m
            let o: Optional<sync const ptr Metrics> := Some(value: m)
            let r: Result<sync const ptr Metrics, String> := Ok(value: m)
            let t: (sync const ptr Metrics, Int) := (m, 1)
            var arr: Array<sync const ptr Metrics> := [m]
            arr[0] := m
            helper(ctx)
        } where {
            fn helper(x) {
                let _ := 1
            }
        }
        """
        try await assertEqualAsync(try await run(validRun), "3\n")

        await assertCompileError(metricsPrelude + """
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        fn bad(x: MixedCtx) {}
        fn main() {
            let m := MixedCtx(p: 1, metrics: Metrics())
            bad(m)
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        fn main() {
            let m := MixedCtx(p: 1, metrics: Metrics())
            helper(m)
        } where {
            fn helper(x) { let _ := 1 }
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct Box<T> { item: T }
        fn main() {
            let m: sync mut ptr Metrics := Metrics()
            let a: Box<sync mut ptr Metrics> := Box(item: m)
            let b: Box<sync const ptr Metrics> := a
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics }
        fn main() {
            let ctx := AppContext(metrics: Metrics())
            ctx.metrics := Metrics()
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics }
        fn main() {
            let p: single mut ptr AppContext := AppContext(metrics: Metrics())
            let q: single const ptr AppContext := take p
        }
        """)
    }

    func testUnborrowableContainerGatingObjectNewtypeAndPhantomRules() async throws {
        let phantom = metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics }
        struct Tag<T> { x: Int }
        fn useView(v: view Tag<AppContext>) {}
        fn main() {
            let t: Tag<AppContext> := Tag<AppContext>(x: 1)
            useView(t)
        }
        """
        try await assertEqualAsync(try await run(phantom), "")

        for bad in [
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn f(x: view AppContext) {}\nfn main() {}",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn f(x: mut AppContext) {}\nfn main() {}",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn f<T>(x: view T) {}\nfn main() { f(AppContext(metrics: Metrics())) }",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nobject O { public var ctx: AppContext }\nfn main() {}",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nnewtype N = AppContext\nfn main() {}",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nnewtype N = Box<AppContext>\nstruct Box<T> { item: T }\nfn main() {}",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn main() { var a: Array<AppContext> := [AppContext(metrics: Metrics())]\nlet _ := a.at(0) }",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn main() { var a: Array<AppContext> := [AppContext(metrics: Metrics())]\nlet _ := a.asSlice() }",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn main() { var a: Array<AppContext> := [AppContext(metrics: Metrics())]\nlet _ := a.asMutSlice() }",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn main() { var a: Array<AppContext> := [AppContext(metrics: Metrics())]\na.withSlice(fn (v: view Slice<AppContext>) { }) }",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn main() { var a: Array<AppContext> := [AppContext(metrics: Metrics())]\nlet _ := a.splitAtMut(1) }",
            metricsPrelude + "struct AppContext { metrics: sync mut ptr Metrics }\nfn main() { var a: Array<AppContext> := [AppContext(metrics: Metrics())]\nfor mut x in a {} }",
        ] {
            await assertCompileError(bad)
        }
    }

    func testUnionMethodsOperatorsMatchAndMetadataExemptions() async throws {
        let positive = metricsPrelude + """
        open std.channels { SendResult }
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        union Mixed = | Empty | Live(p: single mut ptr Int, metrics: sync mut ptr Metrics) {
            public take fn count() -> Int {
                match take self {
                    Empty => return 0
                    Live(p, m) => return m.get() + 1
                }
            }
        }
        fn main() {
            var u: Mixed := Live(p: 2, metrics: Metrics())
            println((take u).count())
            let fresh := Live(p: 1, metrics: Metrics())
            match take fresh {
                Empty => println("empty")
                Live(_, m) => { m.increment(); println(m.get()) }
            }
            let r: SendResult<MixedCtx> := SendResult.Disconnected(value: MixedCtx(p: 1, metrics: Metrics()))
            if r.isDisconnected() {
                println("disconnected")
            }
            let o: Optional<MixedCtx> := Some(value: MixedCtx(p: 2, metrics: Metrics()))
            if o.isSome() {
                println("some")
            }
        }
        """
        try await assertEqualAsync(try await run(positive), "1\n1\ndisconnected\nsome\n")

        await assertCompileError(metricsPrelude + """
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        union Mixed = | Empty | Live(p: single mut ptr Int, metrics: sync mut ptr Metrics) {
            public fn isLive() -> Bool {
                match self { Empty => return false\nLive(_, _) => return true }
            }
        }
        fn main() {
            let u := Mixed.Empty
            let _ := u.isLive()
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        union Mixed = | Empty | Live(p: single mut ptr Int, metrics: sync mut ptr Metrics) {
            public operator ==(a: Mixed, b: Mixed) -> Bool = true
        }
        fn main() {
            let a := Mixed.Empty
            let b := Mixed.Empty
            println(a == b)
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        union Mixed = | Empty | Live(p: single mut ptr Int, metrics: sync mut ptr Metrics)
        fn main() {
            let u := Mixed.Empty
            match u {
                Empty => {}
                Live(_, _) => {}
            }
        }
        """)
        await assertCompileError(metricsPrelude + """
        open std.optional { filter }
        struct AppContext { metrics: sync mut ptr Metrics }
        fn main() {
            var o: Optional<AppContext> := Some(value: AppContext(metrics: Metrics()))
            let _ := filter(take o, fn (x: view AppContext) = true)
        }
        """)
        await assertCompileError(metricsPrelude + """
        open std.optional { isSome }
        struct AppContext { metrics: sync mut ptr Metrics }
        fn main() {
            let o: Optional<AppContext> := Some(value: AppContext(metrics: Metrics()))
            let _ := isSome(o)
        }
        """)
    }

    func testPureReadFieldProjectionAndRejections() async throws {
        let positive = metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        union Sink = | Disabled | Live(metrics: sync mut ptr Metrics) {
            public fn isLive() -> Bool { match self { Disabled => return false\nLive(_) => return true } }
        }
        @effects(Contained)
        fn makeCtx() -> AppContext = AppContext(metrics: Metrics(), env: "prod")
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            if ctx.env == "prod" { println("env") }
            if ctx.metrics.limit > 0 { println("limit") }
            let arr: Array<AppContext> := [ctx]
            if arr[0].env == "prod" { println("arr-env") }
            if arr[0].metrics.limit > 0 { println("arr-limit") }
            if makeCtx().env == "prod" { println("temp") }
            let o: Optional<AppContext> := Some(value: ctx)
            if o.isSome() { println("some") }
            let c := fn [ctx.metrics.limit] () -> Int = ctx.metrics.limit
            println(c())
        }
        """
        try await assertEqualAsync(try await run(positive), "env\nlimit\narr-env\narr-limit\ntemp\nsome\n10\n")

        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn check(x: AppContext) -> Bool = x.env == "prod"
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            if check(ctx) { println("x") }
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            if ctx.metrics.get() > 0 { println("x") }
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        union Sink = | Disabled | Live(metrics: sync mut ptr Metrics) {
            public fn isLive() -> Bool { match self { Disabled => return false\nLive(_) => return true } }
        }
        fn main() {
            let u: Sink := Sink.Disabled
            if u.isLive() { println("x") }
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            if (fn [ctx.metrics] () -> Bool = ctx.metrics.limit > 0)() { println("x") }
        }
        """)
        await assertCompileError(metricsPrelude + """
        union Sink = | Disabled | Live(metrics: sync mut ptr Metrics) {
            public operator ==(a: Sink, b: Sink) -> Bool = true
        }
        fn main() {
            let a: Sink := Sink.Disabled
            let b: Sink := Sink.Disabled
            if a == b { println("x") }
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let a := AppContext(metrics: Metrics(), env: "prod")
            let b := AppContext(metrics: Metrics(), env: "prod")
            println(a == b)
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let a := AppContext(metrics: Metrics(), env: "prod")
            println(a)
        }
        """)
    }

    func testClosuresInvocationsThreadsChannelsAndParallelRejection() async throws {
        let positive = metricsPrelude + """
        open std.channels { channel, SendResult }
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        struct MixedCtx { p: single mut ptr Int, metrics: sync mut ptr Metrics }
        @effects(Sync.Write, Sync.Read)
        fn worker(ctx: AppContext) -> Int {
            ctx.metrics.increment()
            return ctx.metrics.get()
        }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            let f := fn [ctx] () -> Int {
                ctx.metrics.increment()
                return ctx.metrics.get()
            }
            println(f())
            println(f())
            let m := MixedCtx(p: 1, metrics: ctx.metrics)
            let g := fn [take m] () -> Int {
                m.metrics.increment()
                return 1
            }
            println((take g)())
            let h := std.threads.launch(invocation worker(ctx))
            println(std.threads.join(take h))
            let (tx, rx) := channel.bounded<AppContext>(2)
            let sent := tx.trySend(AppContext(metrics: ctx.metrics, env: "x"))
            println(sent.isSent())
            let got := rx.tryRecv()
            if got.isValue() {
                match got {
                    Value(v) => { v.metrics.increment(); println(v.metrics.get()) }
                    Empty => {}
                    Closed => {}
                }
            }
        }
        """
        let expected = "1\n2\n1\n4\ntrue\n5\n"
        try await assertEqualAsync(try await run(positive), expected)
        let cResult = try LilaCBackend.compileAndRun(source: positive)
        XCTAssertEqual(cResult.exitCode, 0, cResult.stderr)
        XCTAssertEqual(cResult.stdout, expected)

        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            let f := fn [ctx, var n := 0] () -> Int { n := n + 1\nreturn n }
            println(f())
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            let f := fn [ctx] () -> Bool = true
            if f() { println("x") }
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            let f: single const ptr () -> Void := take (fn [ctx] () { })
        }
        """)
        await assertCompileError(metricsPrelude + """
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        @effects(Contained)
        fn work(ctx: AppContext) -> Int = 1
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            let inv: single const ptr Invocation<Int> := take invocation work(ctx)
            let _ := execute(take inv)
        }
        """)
        await assertCompileError(metricsPrelude + """
        open std.parallel { offload, collect }
        struct AppContext { metrics: sync mut ptr Metrics, env: String }
        @effects(Contained)
        fn work(ctx: AppContext) -> Int = 1
        fn main() {
            let ctx := AppContext(metrics: Metrics(), env: "prod")
            let p := offload(invocation work(ctx))
            let _ := collect(take p)
        }
        """)
    }

    func testDeinitComptimeStaticReflectionAndEffects() async throws {
        let positive = metricsPrelude + """
        struct Guard {
            metrics: sync mut ptr Metrics
            deinit { self.metrics.increment() }
        }
        union Sink = | Disabled | Live(metrics: sync mut ptr Metrics) {
            public static let empty: Sink := Sink.Disabled
            public static fn disabled() -> Sink = Sink.Disabled
        }
        comptime fn ctDisabled() -> Bool {
            let x: Sink := Sink.Disabled
            match x {
                Disabled => return true
                Live(_) => return false
            }
        }
        comptime fn ctFieldCount() -> Bool {
            let fields := reflect.fields(Guard)
            return fields.count() == 1
        }
        comptime fn ctNotFrozen() -> Bool = reflect.isFrozen(Guard) == false
        comptime fn ctSyncAccess() -> Bool {
            let fields := reflect.fields(Guard)
            let f := fields[0]
            return reflect.pointerAccess(f.type()) == ReflectPointerAccess.Sync
        }
        @effects(Sync.Write, Sync.Read, IO.Console)
        fn main() {
            let m := Metrics()
            {
                let g := Guard(metrics: m)
            }
            println(m.get())
            let s: Sink := Sink.empty
            match s {
                Disabled => println("disabled")
                Live(_) => {}
            }
            println(comptime ctDisabled())
            println(comptime ctFieldCount())
            println(comptime ctNotFrozen())
            println(comptime ctSyncAccess())
        }
        """
        let expected = "1\ndisabled\ntrue\ntrue\ntrue\ntrue\n"
        try await assertEqualAsync(try await run(positive), expected)
        let cResult = try LilaCBackend.compileAndRun(source: positive)
        XCTAssertEqual(cResult.exitCode, 0, cResult.stderr)
        XCTAssertEqual(cResult.stdout, expected)

        await assertCompileError(metricsPrelude + """
        struct Guard {
            metrics: sync mut ptr Metrics
            deinit { self.metrics.increment() }
        }
        @effects(Contained)
        fn main() {
            let g := Guard(metrics: Metrics())
        }
        """)
        await assertCompileError(metricsPrelude + """
        local struct Bad {
            metrics: sync mut ptr Metrics
            deinit { self.metrics.increment() }
        }
        @effects(Pure)
        fn main() {
            let m := Metrics()
            let b := Bad(metrics: m)
        }
        """)
        await assertCompileError(metricsPrelude + """
        union Sink = | Disabled | Live(metrics: sync mut ptr Metrics)
        fn main() {
            comptime {
                let s: Sink := Sink.Live(metrics: Metrics())
            }
        }
        """)
    }

    func testLocalCompositeCopyAndReborrowRules() async throws {
        let source = metricsPrelude + """
        local struct ScopedCtx {
            data: local Slice<Int>
            metrics: sync mut ptr Metrics
        }
        local struct MutScopedCtx {
            win: local MutSlice<Int>
            metrics: sync mut ptr Metrics
        }
        @effects(Contained)
        fn useScoped(s: local ScopedCtx) -> Int = s.data.count()
        @effects(Contained)
        fn useMut(take m: local MutScopedCtx) -> Int = m.win.count()
        @effects(Sync.Write, Sync.Read, IO.Console)
        fn main() {
            var arr: Array<Int> := [1, 2, 3]
            let s: local Slice<Int> := arr.asSlice()
            let sc := ScopedCtx(data: s, metrics: Metrics())
            println(useScoped(sc))
            var arr2: Array<Int> := [4, 5]
            let ms: local MutSlice<Int> := arr2.mutSlice(0, arr2.count())
            let mc := MutScopedCtx(win: ms, metrics: Metrics())
            println(useMut(take mc))
        }
        """
        try await assertEqualAsync(try await run(source), "3\n2\n")
        await assertCompileError(metricsPrelude + """
        local struct MutScopedCtx {
            win: local MutSlice<Int>
            metrics: sync mut ptr Metrics
        }
        fn useMut(m: local MutScopedCtx) {}
        fn main() {
            var arr: Array<Int> := [1]
            let ms: local MutSlice<Int> := arr.mutSlice(0, 1)
            let mc := MutScopedCtx(win: ms, metrics: Metrics())
            useMut(mc)
        }
        """)
    }

    func testRecursiveContainsSyncUnionVMAndCParity() async throws {
        let source = metricsPrelude + """
        struct Step { next: U }
        union U = | UEnd | UStep(step: Step, metrics: sync mut ptr Metrics) {
            public take fn sum() -> Int {
                match take self {
                    UEnd => return 0
                    UStep(s, m) => {
                        match s.next {
                            UEnd => return m.get()
                            UStep(_, _) => return 100
                        }
                    }
                }
            }
        }
        union Chain = | End | Link(metrics: sync mut ptr Metrics, next: Chain) {
            public fn countLinks() -> Int {
                match self {
                    End => return 0
                    Link(_, next) => return 1 + next.countLinks()
                }
            }
        }
        union A = | AEnd | ANode(b: B)
        union B = | BEnd | BNode(a: A, metrics: sync mut ptr Metrics)
        fn main() {
            let m := Metrics()
            let a: Chain := Link(metrics: m, next: End)
            let b: Chain := Link(metrics: m, next: a)
            let c := b
            println(c.countLinks())
            m.increment()
            let u: U := UStep(step: Step(next: UEnd), metrics: m)
            println(u.sum())
            let live: A := ANode(b: BNode(a: AEnd, metrics: m))
            match live {
                AEnd => println(0)
                ANode(bn) => {
                    match bn {
                        BEnd => println(0)
                        BNode(_, m2) => { m2.increment(); println(m2.get()) }
                    }
                }
            }
            let m3 := Metrics()
            let opt: Optional<U> := Some(value: UStep(step: Step(next: UEnd), metrics: m3))
            match opt {
                Some(UStep(_, m4)) => { m4.increment(); println(m4.get()) }
                _ => println(0)
            }
        }
        """
        let expected = "2\n1\n2\n1\n"
        try await assertEqualAsync(try await run(source), expected)
        let cResult = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(cResult.exitCode, 0, cResult.stderr)
        XCTAssertEqual(cResult.stdout, expected)
    }
}
