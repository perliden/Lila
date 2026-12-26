import XCTest
@testable import LilaCompiler

final class LilaSemanticsFixesTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func runFiles(_ files: [(String, String)]) async throws -> String {
        let sources = files.map { LilaSourceFile(name: $0.0, source: $0.1) }
        return try await LilaRunner.runAndCaptureOutput(files: sources)
    }

    private func lowerIR(_ source: String) throws -> IRModule {
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: [LilaParsedFile(name: "main.lila", statements: parsed)],
            requireEntryFile: false
        )
        return try LilaIRLowerer.lowerProgram(checked.lowered)
    }

    // MARK: - 1. Native file-scope destructuring

    func testFileScopeDestructuringNonCopyableWildcardAndNoHiddenTempGlobal() async throws {
        let source = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(Contained)
        fn makePair() -> (Res, Int) {
            return (Res(id: 1), 2)
        }
        fileprivate let (var counter, kept) := (0, "ok")
        let (_, dropped) := makePair()
        @sideEffects(Globals, IO.Console, Blocking)
        fn main() {
            counter := counter + 2
            println(counter)
            println(kept)
            println(dropped)
        }
        """
        try await assertEqualAsync(try await run(source), "1\n2\nok\n2\n")

        let ir = try lowerIR(source)
        XCTAssertFalse(
            ir.globals.contains(where: { $0.name.contains("__tuple_destructure") }),
            "file-scope destructuring must not materialize a hidden tuple global"
        )
        let counterGlobal = try XCTUnwrap(ir.globals.first(where: { $0.name.hasSuffix("counter") }))
        let keptGlobal = try XCTUnwrap(ir.globals.first(where: { $0.name.hasSuffix("kept") }))
        let droppedGlobal = try XCTUnwrap(ir.globals.first(where: { $0.name.hasSuffix("dropped") }))
        XCTAssertTrue(counterGlobal.isMutable, "per-element `var` binding must remain a mutable global")
        XCTAssertFalse(keptGlobal.isMutable)
        XCTAssertFalse(droppedGlobal.isMutable)
        XCTAssertNotNil(counterGlobal.initGroupID)
        XCTAssertEqual(counterGlobal.initFunc, keptGlobal.initFunc)
        XCTAssertEqual(droppedGlobal.initGroupID, droppedGlobal.id)
        // The wildcard element must be dropped inside the grouped initializer.
        let initFn = ir.functions[try XCTUnwrap(droppedGlobal.initFunc)]
        let hasDrop = initFn.blocks.flatMap(\.instructions).contains {
            if case .dropValue = $0 { return true }
            return false
        }
        XCTAssertTrue(hasDrop, "wildcard element must drop immediately in the destructuring initializer")
    }

    func testModuleConstantDestructuringFoldsAndResolvesAtComptime() async throws {
        let lib = ("lib.lila", """
        module ConstLib
        public let (BASE, OFFSET) := (40, 2)
        public let TOTAL := BASE + OFFSET
        """)
        let main = ("main.lila", """
        open ConstLib { BASE, OFFSET, TOTAL }
        comptime {
            if BASE != 40 or OFFSET != 2 or TOTAL != 42 {
                compileError("bad module constant destructuring")
            }
        }
        fn main() {
            println(BASE)
            println(OFFSET)
            println(TOTAL)
        }
        """)
        try await assertEqualAsync(try await runFiles([lib, main]), "40\n2\n42\n")

        let visLib = ("vislib.lila", """
        module VisLib
        fileprivate let (HIDDEN_A, HIDDEN_B) := (1, 2)
        public let (PUB_A, PUB_B) := (3, 4)
        public fn hiddenSum() -> Int = HIDDEN_A + HIDDEN_B
        """)
        let visMain = ("vis_main.lila", """
        open VisLib { PUB_A, PUB_B, hiddenSum }
        fn main() {
            println(PUB_A + PUB_B)
            println(hiddenSum())
        }
        """)
        try await assertEqualAsync(try await runFiles([visLib, visMain]), "7\n3\n")
    }

    // MARK: - 2. Borrowed tuple pattern field references

    func testBorrowedTupleViewsReferenceOriginalFieldsAtIRAndRuntime() async throws {
        let source = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            var pair := (Res(id: 1), 5)
            let v: view (Res, Int) := pair
            let (r, n) := v
            match pair {
                (mr, mn) => { println(r.id + n + mr.id + mn) }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "12\n1\n")

        let ir = try lowerIR(source)
        let mainID = try XCTUnwrap(ir.funcIDByName["main"])
        let mainFn = ir.functions[mainID]
        var definingInst: [IRReg: IRInst] = [:]
        for block in mainFn.blocks {
            for inst in block.instructions {
                switch inst {
                case .loadConst(let dst, _), .copy(let dst, _), .unary(let dst, _, _),
                     .binary(let dst, _, _, _), .numericConvert(let dst, _, _),
                     .loadGlobal(let dst, _), .takeGlobal(let dst, _, _),
                     .allocCell(let dst, _), .loadCell(let dst, _),
                     .constructStruct(let dst, _, _), .constructObject(let dst, _, _),
                     .constructSyncObject(let dst, _, _), .constructUnion(let dst, _, _, _),
                     .constructBuffer(let dst, _, _), .getField(let dst, _, _),
                     .getUnionTag(let dst, _), .getUnionField(let dst, _, _),
                     .refLocal(let dst, _), .refGlobal(let dst, _), .refCell(let dst, _),
                     .refPointer(let dst, _), .refField(let dst, _, _, _),
                     .loadRef(let dst, _), .makeLocalPtrFromRef(let dst, _, _),
                     .allocPointer(let dst, _, _), .convertPointer(let dst, _, _),
                     .derefPointer(let dst, _), .initMoveFlag(let dst, _),
                     .makeClosure(let dst, _, _), .loadCapture(let dst, _),
                     .callDirect(let dst, _, _), .callIndirect(let dst, _, _),
                     .intrinsic(let dst, _, _, _), .reflect(let dst, _, _, _),
                     .reflectMethod(let dst, _, _, _, _), .createInvocation(let dst, _, _, _):
                    definingInst[dst] = inst
                default:
                    break
                }
            }
        }
        var fieldBackedPtrCount = 0
        for inst in mainFn.blocks.flatMap(\.instructions) {
            guard case .makeLocalPtrFromRef(_, _, let ref) = inst else { continue }
            if case .refField? = definingInst[ref] {
                fieldBackedPtrCount += 1
            }
        }
        XCTAssertGreaterThanOrEqual(
            fieldBackedPtrCount,
            2,
            "view bindings from `let` destructuring and `match` must be built from field refs"
        )
        for inst in mainFn.blocks.flatMap(\.instructions) {
            guard case .refLocal(_, let target) = inst else { continue }
            if case .getField? = definingInst[target] {
                XCTFail("view binding must not take a ref_local of a copied field register")
            }
        }
    }

    // MARK: - 3. Fresh non-copyable rvalue ownership transfer

    func testFreshNonCopyableRvalueOwnsOnceAcrossFunctionArrayAndChannelAlias() async throws {
        let ordinaryAndArray = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(Contained)
        fn consume(x: Res) {}
        @sideEffects(IO.Console, Blocking)
        fn main() {
            consume(Res(id: 1))
            println("--")
            var arr: Array<Res> := []
            arr.add(Res(id: 2))
            println("--")
        }
        """
        try await assertEqualAsync(try await run(ordinaryAndArray), "1\n--\n--\n2\n")

        let channelSource = """
        open std.channels {
            oneshot, channel, mpsc,
            SendResult, TrySendResult, RecvResult, TryRecvResult,
            OneShotSender, OneShotReceiver,
            Sender, Receiver,
            MpscSender, MpscReceiver
        }
        struct Res { id: Int, deinit { println(self.id) } }
        alias sendRes = std.channels.oneshot.send<Res>
        @sideEffects(IO.Console, Blocking, Channels.Send)
        fn sendVia(take tx: single mut ptr OneShotSender<Res>, id: Int) -> SendResult<Res> {
            return oneshot.send(take tx, Res(id: id))
        }
        @sideEffects(IO.Console, Blocking, Channels)
        fn main() {
            {
                let (tx, rx) := oneshot.create<Res>()
                let sendFn := sendRes
                let _ := sendFn(take tx, Res(id: 5))
                println("after-alias")
            }
            {
                let (tx2, rx2) := oneshot.create<Res>()
                let _ := sendVia(take tx2, 6)
                println("after-wrapper")
            }
        }
        """
        try await assertEqualAsync(try await run(channelSource), "after-alias\n5\nafter-wrapper\n6\n")
    }

    // MARK: - 4. Whole-target assignment through bare `mut T`

    func testMutBorrowWholeTargetAssignmentLocalsParamsLoopsAndDropsOldValue() async throws {
        let source = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(IO.Console, Blocking)
        fn setInt(x: mut Int) {
            x := 42
        }
        @sideEffects(IO.Console, Blocking)
        fn replaceRes(r: mut Res) {
            r := Res(id: 2)
        }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            var n := 1
            setInt(mut n)
            println(n)

            var r := Res(id: 1)
            {
                let m: mut Res := mut r
                m := Res(id: 2)
            }
            replaceRes(mut r)
            println(r.id)

            var arr: Array<Res> := [Res(id: 3), Res(id: 4)]
            for mut x in arr {
                x := Res(id: x.id + 10)
            }
            println("after")
            {
                let m: mut Res := arr.atMut(0)
                m := Res(id: 100)
            }
            println("end")
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "42\n1\n2\n2\n3\n4\nafter\n13\nend\n14\n100\n2\n"
        )
    }

    func testMutBorrowPointerSlotRebindingAndDeepConstImmutability() async throws {
        let slots = """
        struct Res { id: Int, deinit { println(self.id) } }
        struct Plain { v: Int }
        @sideEffects(IO.Console, Blocking)
        fn main() {
            var slot: single const ptr Res := Res(id: 1)
            {
                let m: mut (single const ptr Res) := mut slot
                m := Res(id: 2)
                println(m.id)
            }
            println(slot.id)

            var slot2: single mut ptr Res := Res(id: 3)
            {
                let m: mut (single mut ptr Res) := mut slot2
                m := Res(id: 4)
                println(m.id)
            }
            println(slot2.id)

            var multi: multiple const ptr Plain := Plain(v: 5)
            {
                let m: mut (multiple const ptr Plain) := mut multi
                m := Plain(v: 6)
                println(m.v)
            }
            println(multi.v)
        }
        """
        try await assertEqualAsync(
            try await run(slots),
            "1\n2\n2\n3\n4\n4\n6\n6\n4\n2\n"
        )

        let linkRebind = """
        open std.collections
        isolated object Store {
            var arr: Array<link Node> := []
            public fn init() {
                self.arr.add(Node(v: 1))
                self.arr.add(Node(v: 2))
            }
            public mutating fn rebind() {
                {
                    let s: mut (link Node) := self.arr.atMut(0)
                    s := Node(v: 9)
                }
                for mut slot in self.arr {
                    slot := Node(v: slot.v + 10)
                }
            }
            public mutating fn total() -> Int = self.arr.get(0).v + self.arr.get(1).v
        } where {
            struct Node { v: Int }
        }
        fn main() {
            var s := Store()
            println(s.total())
            s.rebind()
            println(s.total())
        }
        """
        try await assertEqualAsync(try await run(linkRebind), "3\n31\n")

        let constFieldWrite = """
        struct Data { v: Int }
        fn main() {
            var slot: single const ptr Data := Data(v: 1)
            let m: mut (single const ptr Data) := mut slot
            m.v := 2
        }
        """
        await assertThrowsAsync(try await run(constFieldWrite)) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .pointerError(let msg) = typedErr.kind else {
                XCTFail("expected pointerError, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("read-only"), "unexpected message: \(msg)")
        }
    }

    // MARK: - 5. Non-Pure narrowed drop-site deinit effects

    func testNarrowedNonPureDropSiteDeinitEffectChecksAndAllowedCaller() async throws {
        let rejectedCases: [(String, String)] = [
            ("local variable", """
            struct Res { id: Int, deinit { println(self.id) } }
            @sideEffects(Contained) fn makeRes() -> Res = Res(id: 1)
            @sideEffects(Contained)
            fn bad() {
                let r := makeRes()
                let _ := r.id
            }
            fn main() {}
            """),
            ("temporary expression", """
            struct Res { id: Int, deinit { println(self.id) } }
            @sideEffects(Contained) fn makeRes() -> Res = Res(id: 1)
            @sideEffects(Contained)
            fn bad() {
                makeRes()
            }
            fn main() {}
            """),
            ("destructuring 'let'", """
            struct Res { id: Int, deinit { println(self.id) } }
            @sideEffects(Contained) fn makePair() -> (Res, Int) = (Res(id: 1), 9)
            @sideEffects(Contained)
            fn bad() {
                let (_, y) := makePair()
                let _ := y
            }
            fn main() {}
            """),
            ("match subject", """
            struct Res { id: Int, deinit { println(self.id) } }
            @sideEffects(Contained) fn makeOpt() -> Optional<Res> = Some(Res(id: 1))
            @sideEffects(Contained)
            fn bad() {
                match makeOpt() {
                    Some(r) => { let _ := r.id }
                    None => {}
                }
            }
            fn main() {}
            """),
            ("local variable 'w'", """
            struct Res { id: Int, deinit { println(self.id) } }
            struct Wrap { item: Res }
            @sideEffects(Contained) fn makeRes() -> Res = Res(id: 1)
            @sideEffects(Contained) fn makeWrap() -> Wrap = Wrap(item: makeRes())
            @sideEffects(Contained)
            fn bad() {
                let w := makeWrap()
                let _ := w.item.id
            }
            fn main() {}
            """),
            ("local variable 'a'", """
            struct Res { id: Int, deinit { println(self.id) } }
            @sideEffects(Contained) fn makeRes() -> Res = Res(id: 1)
            @sideEffects(Contained) fn makeArr() -> Array<Res> = [makeRes()]
            @sideEffects(Contained)
            fn bad() {
                let a := makeArr()
                let _ := a.count()
            }
            fn main() {}
            """),
            ("local variable 'n'", """
            object Noisy {
                public let x: Int
                @sideEffects(Contained) public fn init(x: Int) { self.x := x }
                @sideEffects(IO.Console) deinit { println(self.x) }
            }
            @sideEffects(Contained) fn makeNoisy() -> Noisy = Noisy(x: 1)
            @sideEffects(Contained)
            fn bad() {
                let n := makeNoisy()
                let _ := n.x
            }
            fn main() {}
            """),
        ]

        for (contextFragment, source) in rejectedCases {
            await assertThrowsAsync(try await run(source)) { error in
                guard let typedErr = error as? LilaCompileError,
                      case let .sideEffectNotPermitted(operation, required, allowed) = typedErr.kind else {
                    XCTFail("expected sideEffectNotPermitted for \(contextFragment), got \(error)")
                    return
                }
                XCTAssertTrue(
                    operation.contains("dropping") && operation.contains(contextFragment),
                    "expected deinit drop operation mentioning \(contextFragment), got: \(operation)"
                )
                XCTAssertTrue(required.contains("IO.Console"), "expected IO.Console, got: \(required)")
                XCTAssertEqual(allowed, "Contained")
                XCTAssertNotNil((error as? LilaCompileError)?.span)
            }
        }

        let allowed = """
        struct Res { id: Int, deinit { println(self.id) } }
        @sideEffects(Contained) fn makeRes() -> Res = Res(id: 1)
        @sideEffects(IO.Console, Blocking)
        fn main() {
            let r := makeRes()
            println(r.id)
        }
        """
        try await assertEqualAsync(try await run(allowed), "1\n1\n")

        let inheritedStructDeinitBound = """
        @sideEffects(Contained)
        fn bad() {
            struct Local { v: Int, deinit { println(self.v) } }
            let l := Local(v: 1)
            let _ := l.v
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(inheritedStructDeinitBound)) { error in
            guard let typedErr = error as? LilaCompileError,
                  case let .sideEffectNotPermitted(_, required, allowed) = typedErr.kind else {
                XCTFail("expected sideEffectNotPermitted for local struct deinit, got \(error)")
                return
            }
            XCTAssertTrue(required.contains("IO.Console"))
            XCTAssertEqual(allowed, "Contained")
        }
    }
}
