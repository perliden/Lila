import XCTest
@testable import LilaCompiler

final class LilaNonTakeParameterAutoBorrowingTests: LilaTestCase {
    private func assertMatchesVM(
        _ source: String,
        expectedOutput: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmIO = try await LilaRunner.runAndCaptureIO(source: source)
        XCTAssertEqual(vmIO.stdout, expectedOutput, "VM stdout mismatch", file: file, line: line)
        let cResult = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(cResult.exitCode, 0, "C exit: \(cResult.exitCode)\n\(cResult.stderr)", file: file, line: line)
        XCTAssertEqual(cResult.stdout, expectedOutput, "C stdout mismatch", file: file, line: line)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void = { _ in }
    ) async {
        do {
            try LilaRunner.checkOnly(files: [LilaSourceFile(name: "main.lila", source: source)])
            XCTFail("Expected compile error for source:\n\(source)", file: file, line: line)
        } catch let err as LilaCompileError {
            check(err)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    func testPrintAndForwardingNonTakeBorrowsSinglePointersAndLeavesLive() async throws {
        let source = """
        struct Box { v: Int }
        @effects(IO.Console)
        fn main() {
            let p: single mut ptr Box := Box(v: 7)
            println(p)
            println(p.v)
            p |> println()
            p.v := 8
            println(p.v)

            let cp: single const ptr Box := Box(v: 9)
            println(cp)
            println(cp.v)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "Box(v: 7)\n7\nBox(v: 7)\n8\nBox(v: 9)\n9\n")
    }

    func testFreshTemporariesCallerOwnedReverseOrderAndShortCircuit() async throws {
        let source = """
        open std.convert { intToString }
        struct Res {
            id: Int
            deinit { println("drop:" ++ intToString(self.id)) }
        }
        @effects(IO.Console)
        fn check(r: Res) -> Bool {
            println("check:" ++ intToString(r.id))
            return true
        }
        @effects(IO.Console)
        fn pair(a: Res, b: Res) -> Int {
            println("pair")
            return a.id + b.id
        }
        @effects(IO.Console)
        fn main() {
            let _ := false and check(Res(id: 1))
            let _ := true and check(Res(id: 2))
            let _ := pair(Res(id: 3), Res(id: 4))
            println("after")
        }
        """
        try await assertMatchesVM(
            source,
            expectedOutput: "check:2\ndrop:2\npair\ndrop:4\ndrop:3\nafter\n"
        )
    }

    func testNonTakeGenericSinglePointerReadOnlyAliasingAndMatch() async throws {
        let source = """
        object Box {
            public var v: Int
            @effects(Pure) public fn init(v: Int) { self.v := v }
            @effects(Pure) public fn get() -> Int = self.v
        }
        struct Holder { buf: single mut ptr Box }
        fn pairInspect<T>(a: T, b: T) -> Int = 1
        fn inspect<T>(x: T) -> Int {
            let v: view T := x
            return 1
        }
        fn readHolder(h: Holder) -> Int {
            let v: view Box := h.buf
            return h.buf.v + v.v + h.buf.get()
        }
        fn hasPositive(opt: Optional<single mut ptr Box>) -> Bool {
            match opt {
                Some(v) => { return v.v > 0 }
                None => { return false }
            }
        }
        fn main() {
            let p: single mut ptr Box := Box(v: 5)
            println(pairInspect(p, p))
            println(inspect(p))
            p.v := 6
            println(p.v)

            let h := Holder(buf: Box(v: 4))
            println(readHolder(h))

            var slot: Optional<single mut ptr Box> := Some(Box(v: 8))
            println(hasPositive(slot))
            println(slot.isSome())
        }
        """
        try await assertMatchesVM(source, expectedOutput: "1\n1\n6\n12\ntrue\ntrue\n")
    }

    func testLifetimeFromFreshTemporaryDirectUseVsBinding() async throws {
        let allowed = """
        @lifetime(x)
        fn peek(x: Array<Int>) -> view Int {
            return x.at(0)
        }
        fn main() {
            println(peek([1, 2]))
        }
        """
        try await assertMatchesVM(allowed, expectedOutput: "1\n")

        await assertCompileError("""
        @lifetime(x)
        fn peek(x: Array<Int>) -> view Int {
            return x.at(0)
        }
        fn main() {
            let v := peek([1, 2])
            println(v)
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("expected pointerError, got \(err)")
            }
        }
    }

    func testOwnedReadOnlyCallableAutoBorrowedByNonTakeGeneric() async throws {
        let source = """
        struct Box { v: Int }
        fn apply<F: Callable(Int) -> Int>(f: F, x: Int) -> Int = f(x)
        fn main() {
            let buf: single mut ptr Box := Box(v: 10)
            let f := @effects(Contained) fn [take buf] (x: Int) -> Int = buf.v + x
            println(apply(f, 1))
            println(apply(f, 2))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "11\n12\n")
    }

    func testUntypedWhereInferenceAndCollectionMutatorTakes() async throws {
        let source = """
        object Box {
            public var v: Int
            @effects(Pure) public fn init(v: Int) { self.v := v }
        }
        fn makePtr() -> single mut ptr Box = Box(v: 11)
        fn runHelpers() {
            let p: single mut ptr Box := Box(v: 7)
            println(readHelper(p))
            println(readHelper(makePtr()))
            let b := Box(v: 3)
            println(readHelper(b))
        } where {
            fn readHelper(x) -> Int = x.v
        }
        fn main() {
            runHelpers()
            var arr: Array<single mut ptr Box> := []
            let first: single mut ptr Box := Box(v: 1)
            arr.add(take first)
            let second: single mut ptr Box := Box(v: 2)
            arr[0] := take second
            arr.add(Box(v: 4))
            println(arr.at(0).v)
            println(arr.at(1).v)
            var nums: Array<Int> := []
            nums.add(42)
            println(nums.at(0))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "7\n11\n3\n2\n4\n42\n")
    }

    func testRejectsTakeMarkersOnNonTakeParametersAndMutators() async {
        for source in [
            """
            struct Box { v: Int }
            fn main() {
                let p: single mut ptr Box := Box(v: 1)
                println(take p)
            }
            """,
            """
            struct Box { v: Int }
            fn main() {
                var slot: Optional<single mut ptr Box> := Some(Box(v: 1))
                println(take slot)
            }
            """,
            """
            struct Box { v: Int }
            fn main() {
                var p: single mut ptr Box := Box(v: 1)
                take p |> println()
            }
            """,
            """
            struct Box { v: Int }
            fn main() {
                var arr: Array<single mut ptr Box> := []
                let p: single mut ptr Box := Box(v: 1)
                arr.add(p)
            }
            """,
            """
            struct Box { v: Int }
            fn main() {
                var arr: Array<single mut ptr Box> := [Box(v: 1)]
                let p: single mut ptr Box := Box(v: 2)
                arr[0] := p
            }
            """,
        ] {
            await assertCompileError(source) { err in
                guard case .pointerError = err.kind else {
                    return XCTFail("expected pointerError, got \(err)")
                }
            }
        }
    }

    func testRejectsBareSinglePointerParametersInFunctionsAliasesCallablesAndErasedTypes() async {
        for source in [
            "struct U { v: Int }\nfn f(p: single const ptr U) {}",
            "struct U { v: Int }\nfn f(p: single mut ptr U) {}",
            "struct U { v: Int }\nalias P = single mut ptr U\nfn f(p: P) {}",
            "fn f(cb: (single const ptr Int) -> Int) {}",
            "fn f<F: Callable(single const ptr Int) -> Int>() {}",
            "fn f(inv: single const ptr Invocation<Int>) {}",
        ] {
            await assertCompileError(source) { err in
                guard case .pointerError = err.kind else {
                    return XCTFail("expected pointerError, got \(err) for \(source)")
                }
            }
        }
    }

    func testRejectsTakeAndMutationOnNonTakeGenericParametersAndBadReturns() async {
        for source in [
            """
            typespec HasGet = object {
                fn get() -> Int
            }
            fn inspect<T: HasGet>(x: T) -> Int { return (take x).get() }
            fn main() {}
            """,
            """
            object Box {
                public var v: Int
                public fn init(v: Int) { self.v := v }
            }
            struct Holder { buf: single mut ptr Box }
            fn inspect(h: Holder) -> Int { h.buf.v := 2; return 0 }
            fn main() {}
            """,
            """
            isolated object G {
                let v: Int := 1
                public fn get() -> Int = self.v
            }
            fn inspect<T>(x: T) -> T { return x }
            fn main() {
                let g := G()
                let _ := inspect(g)
            }
            """,
            """
            isolated object G {
                let v: Int := 1
                public fn get() -> Int = self.v
            }
            fn identity<T>(x: T) -> T = x
            fn main() {
                let g := G()
                let _ := identity(g)
            }
            """,
            """
            isolated object G {
                let v: Int := 1
                public fn get() -> Int = self.v
            }
            fn takePlain(x: G) -> Int { return 0 }
            fn bad(x: G) -> Int { let _ := take x; return 0 }
            fn main() {}
            """,
        ] {
            await assertCompileError(source) { err in
                // Accept pointerError or type mismatch from concrete instance rules.
                switch err.kind {
                case .pointerError, .typeMismatch: break
                default: XCTFail("unexpected error \(err) for source:\n\(source)")
                }
            }
        }
    }

    func testRejectsOperatorTakeAndRelaxesNonCopyableOperands() async throws {
        await assertCompileError("""
        typespec TakeAddable = object {
            operator +(a: Self, take b: Self) -> Self
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else { return XCTFail("expected pointerError, got \(err)") }
        }
        await assertCompileError("""
        object Totals {
            public let value: Int
            public fn init(value: Int) { self.value := value }
            public operator +(a: Self, take b: Self) -> Self { return a }
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else { return XCTFail("expected pointerError, got \(err)") }
        }

        let relaxed = """
        struct Data { v: Int }
        object Box {
            isolated var p: single mut ptr Data
            @effects(Contained) public fn init(take p: single mut ptr Data) { self.p := take p }
            @effects(Contained) public fn get() -> Int = self.p.v
            public operator +(a: Self, b: Self) -> Int {
                return a.get() + b.get()
            }
        }
        fn main() {
            let a := Box(p: Data(v: 1))
            let b := Box(p: Data(v: 2))
            println(a + b)
        }
        """
        try await assertMatchesVM(relaxed, expectedOutput: "3\n")
    }

    func testFreshTemporaryDeinitEffectsCheckedAtCallerAndInPureReadConditions() async {
        await assertCompileError("""
        struct Res { id: Int, deinit { println("drop") } }
        @effects(Pure)
        fn inspect<T>(x: T) -> Int = 0
        @effects(Pure)
        fn bad() {
            let _ := inspect(Res(id: 1))
        }
        fn main() {}
        """) { err in
            switch err.kind {
            case .pureViolation: break
            default: XCTFail("expected pureViolation, got \(err)")
            }
        }

        await assertCompileError("""
        var counter: Int := 0
        struct Res {
            id: Int
            deinit { counter := counter + 1 }
        }
        @effects(IO.Console)
        fn check(r: Res) -> Bool = true
        fn main() {
            let _ := false and check(Res(id: 1))
        }
        """) { err in
            switch err.kind {
            case .pureReadConditionViolation: break
            default: XCTFail("expected pureReadConditionViolation, got \(err)")
            }
        }
    }

    func testReflectionReportsValueForNonTakeGenericAndTakeForConcreteTakeParams() async throws {
        let source = """
        isolated object G {
            let v: Int := 1
            public fn get() -> Int = self.v
        }
        struct Box { v: Int }
        fn inspectBox(x: Box) -> Int = x.v
        fn takeG(take g: G) -> Int = 0
        fn takePtr(take p: single mut ptr G) -> Int = 0
        comptime {
            let a := reflect.params(inspectBox)[0]
            if a.access() != ReflectParamAccess.Value or a.isMutable() or a.isTransferred() {
                compileError("inspectBox param reflection mismatch")
            }
            let c := reflect.params(takeG)[0]
            if c.access() != ReflectParamAccess.Take or not c.isTransferred() {
                compileError("takeG param reflection mismatch")
            }
            let d := reflect.params(takePtr)[0]
            if d.access() != ReflectParamAccess.Single or not d.isMutable() or not d.isTransferred() {
                compileError("takePtr param reflection mismatch")
            }
        }
        fn main() {}
        """
        try await assertMatchesVM(source, expectedOutput: "")
    }

    func testPureGenericWrapperFreshTemporaryDropsAtCallerWithoutAdapts() async throws {
        let source = """
        open std.convert { intToString }
        struct Res {
            id: Int
            deinit { println("drop:" ++ intToString(self.id)) }
        }
        @effects(Pure)
        fn inspect<T>(x: T) -> Int = 1
        @effects(IO.Console)
        fn main() {
            println(inspect(Res(id: 5)))
            println("done")
        }
        """
        try await assertMatchesVM(source, expectedOutput: "1\ndrop:5\ndone\n")
    }

    func testConstructorsAndExplicitInitTakeRules() async throws {
        let source = """
        open std.convert { intToString }
        struct Item {
            id: Int
            deinit { println("item:" ++ intToString(self.id)) }
        }
        struct Box { item: Item }
        object Holder {
            public let item: Item
            @effects(Contained)
            public fn init(take item: Item) { self.item := take item }
        }
        fn main() {
            let a := Item(id: 1)
            let b := Box(item: take a)
            let c := Item(id: 2)
            let h := Holder(item: take c)
            println(b.item.id)
            println(h.item.id)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "1\n2\nitem:2\nitem:1\n")

        await assertCompileError("""
        struct Item { id: Int, deinit {} }
        object Holder {
            public let item: Item
            public fn init(item: Item) { self.item := item }
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else { return XCTFail("expected pointerError, got \(err)") }
        }
    }

    func testRejectsUnborrowableCopyableContainingSyncSinglePointerAutoBorrow() async {
        await assertCompileError("""
        synchronized object Counter {
            var n: Int
            public fn init() { self.n := 0 }
        }
        @effects(Contained)
        fn inspect<T>(x: T) -> Int = 0
        @effects(Contained)
        fn bad(p: single mut ptr Array<sync mut ptr Counter>) -> Int {
            return inspect<single mut ptr Array<sync mut ptr Counter>>(p)
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else { return XCTFail("expected pointerError, got \(err)") }
        }
    }

    func testClosureTakeInferenceAndFunctionTypeTakeInvariance() async throws {
        let positive = """
        isolated object Graph {
            let v: Int := 1
            public fn get() -> Int = self.v
        }
        fn use(f: (take Graph) -> Int, take g: Graph) -> Int = f(take g)
        fn main() {
            println(use(fn (take x) = x.get(), Graph()))
        }
        """
        try await assertMatchesVM(positive, expectedOutput: "1\n")

        await assertCompileError("""
        isolated object Graph {
            let v: Int := 1
            public fn get() -> Int = self.v
        }
        fn use(f: (take Graph) -> Int, take g: Graph) -> Int = f(take g)
        fn main() {
            println(use(fn (x) = x.get(), Graph()))
        }
        """) { err in
            guard case .closureError = err.kind else { return XCTFail("expected closureError, got \(err)") }
        }

        await assertCompileError("""
        isolated object Graph {
            let v: Int := 1
            public fn get() -> Int = self.v
        }
        fn read(g: Graph) -> Int = g.get()
        fn use(f: (take Graph) -> Int, take g: Graph) -> Int = f(take g)
        fn main() {
            println(use(read, Graph()))
        }
        """) { err in
            guard case .typeMismatch = err.kind else { return XCTFail("expected typeMismatch, got \(err)") }
        }
    }

    func testArrayOverwriteDropEffectsAndIsolatedFieldReadOnlyArgument() async throws {
        let source = """
        open std.convert { toString }
        object Box {
            public var v: Int
            @effects(Pure) public fn init(v: Int) { self.v := v }
        }
        isolated object Holder {
            isolated let buf: single mut ptr Box
            @effects(Contained)
            public fn init() { self.buf := Box(v: 1) }
            @effects(IO.Console)
            public fn show() { println(self.buf) }
        }
        fn main() {
            let h := Holder()
            h.show()
        }
        """
        try await assertMatchesVM(source, expectedOutput: "Box(v: 1)\n")

        await assertCompileError("""
        struct Res { id: Int, deinit { println("drop") } }
        @effects(Contained)
        fn bad() {
            var a: Array<Res> := [Res(id: 1)]
            a[0] := Res(id: 2)
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("expected sideEffectNotPermitted, got \(err)")
            }
        }
    }

    func testReflectionInvocationGenericSpecializedNonTakeAndTake() async throws {
        let source = """
        isolated object G {
            let v: Int := 1
            public fn get() -> Int = self.v
        }
        fn inspect<T>(x: T) -> Int = 0
        fn takeIt<T>(take x: T) -> Int = 0
        fn checkInv(take comptime inv: single const ptr Invocation<Int>) -> Bool {
            comptime {
                let a := reflect.args(inv)[0]
                if a.access() != ReflectParamAccess.Value or a.isMutable() or a.isTransferred() {
                    compileError("value mismatch")
                }
            }
            return true
        }
        fn checkTake(take comptime inv: single const ptr Invocation<Int>) -> Bool {
            comptime {
                let a := reflect.args(inv)[0]
                if a.access() != ReflectParamAccess.Take or not a.isTransferred() {
                    compileError("take mismatch")
                }
            }
            return true
        }
        fn main() {
            let p: single mut ptr G := G()
            println(checkInv(invocation inspect(p)))
            let q: single mut ptr G := G()
            println(checkTake(invocation takeIt<single mut ptr G>(take q)))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "true\ntrue\n")
    }
}
