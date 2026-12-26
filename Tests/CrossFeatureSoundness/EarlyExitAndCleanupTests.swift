import XCTest
@testable import LilaCompiler

final class EarlyExitAndCleanupTests: LilaTestCase {
    // MARK: - 1. `try` inside `for view`, `for mut`, `for [var] item in iter`, tuple `for`

    func testRUN_tryInsideForViewMutIterAndTupleLoopsDropsBeforeUnlock() async throws {
        let source = """
        open std.convert { intToString }
        struct Box { v: Int }
        struct Tracer {
            id: Int
            deinit { println("drop:" ++ intToString(self.id)) }
        }

        fn failOnTwo(x: Int) -> Result<Int, String> {
            if x == 2 { return Err("boom") }
            return Ok(x * 10)
        }

        fn runForView(items: Array<Box>) -> Result<Int, String> {
            var acc := 0
            for view item in items {
                let g := Tracer(id: item.v)
                let v := try failOnTwo(item.v)
                acc := acc + v + g.id
            }
            return Ok(acc)
        }

        fn runForMut(items: mut Array<Box>) -> Result<Int, String> {
            for mut item in items {
                let g := Tracer(id: item.v)
                let v := try failOnTwo(item.v)
                item.v := v + g.id - g.id
            }
            return Ok(0)
        }

        fn runForMutTuple(pairs: mut Array<(Box, Box)>) -> Result<Int, String> {
            for mut (a, b) in pairs {
                let g := Tracer(id: a.v + b.v)
                let v := try failOnTwo(a.v)
                a.v := v
                b.v := b.v + g.id
            }
            return Ok(0)
        }

        fn runForIter(items: Array<Box>) -> Result<Int, String> {
            for item in items.iter() {
                let g := Tracer(id: item.v)
                let v := try failOnTwo(item.v)
                println("ok:" ++ intToString(v + g.id))
            }
            return Ok(0)
        }

        fn main() {
            var xs := [Box(v: 1), Box(v: 2), Box(v: 3)]
            match runForView(xs) {
                Err(msg) => { println("view:" ++ msg) }
                Ok(_) => { println("bad") }
            }
            xs.add(Box(v: 4)) // borrow lock released after try unwind
            match runForMut(mut xs) {
                Err(msg) => { println("mut:" ++ msg) }
                Ok(_) => { println("bad") }
            }
            xs[0] := Box(v: 99) // exclusive lock released after try unwind

            var ps := [(Box(v: 1), Box(v: 10)), (Box(v: 2), Box(v: 20))]
            match runForMutTuple(mut ps) {
                Err(msg) => { println("tup:" ++ msg) }
                Ok(_) => { println("bad") }
            }
            ps.add((Box(v: 3), Box(v: 30))) // tuple sibling lock released after try unwind

            match runForIter(xs) {
                Err(msg) => { println("iter:" ++ msg) }
                Ok(_) => { println("bad") }
            }
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertTrue(res.stdout.contains("drop:1\ndrop:2\nview:boom\n"), "got: \(res.stdout)")
        XCTAssertTrue(res.stdout.contains("mut:boom\n"), "got: \(res.stdout)")
        XCTAssertTrue(res.stdout.contains("tup:boom\n"), "got: \(res.stdout)")
        XCTAssertTrue(res.stdout.contains("iter:boom\n"), "got: \(res.stdout)")
    }

    func testRUN_bareTryDropsOwnedOkPayloadAndDestructureDiscard() async throws {
        let source = """
        open std.convert { intToString }
        struct Res {
            id: Int
            deinit { println("d:" ++ intToString(self.id)) }
        }

        @sideEffects(Contained)
        fn openRes(id: Int) -> Result<Res, String> {
            return Ok(Res(id: id))
        }

        @sideEffects(Contained)
        fn openPair() -> Result<(Res, Res), String> {
            return Ok((Res(id: 1), Res(id: 2)))
        }

        @sideEffects(Contained)
        fn openErrPair() -> Result<(Res, Res), String> {
            return Err("nope")
        }

        fn work() -> Result<Int, String> {
            try openRes(7)
            let (_, kept) := try openPair()
            println("kept:" ++ intToString(kept.id))
            let (_, _) := try openErrPair()
            return Ok(0)
        }

        fn main() {
            match work() {
                Err(e) => { println("err:" ++ e) }
                Ok(_) => { println("bad") }
            }
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        // Bare `try openRes(7)` must drop 7 immediately; destructure `_` drops 1 immediately; kept 2 drops on err unwind.
        XCTAssertEqual(res.stdout, "d:7\nd:1\nkept:2\nd:2\nerr:nope\n")
    }

    func testPOS_lifetimeEarlyReturnInsideBorrowLoops() throws {
        let source = """
        struct Box { v: Int }
        @lifetime(items)
        fn findView(items: Array<Box>, target: Int) -> Optional<view Box> {
            for view item in items {
                if item.v == target { return Some(item) }
            }
            return None
        }

        @lifetime(mut items)
        fn findMut(items: mut Array<Box>, target: Int) -> Optional<mut Box> {
            for mut item in items {
                if item.v == target { return Some(item) }
            }
            return None
        }

        @lifetime(copy ms)
        fn findInIterMut(ms: mut MutSlice<Box>, target: Int) -> Optional<mut Box> {
            for item in ms.iterMut() {
                if item.v == target { return Some(item) }
            }
            return None
        }

        fn main() {
            var xs := [Box(v: 1), Box(v: 2), Box(v: 3)]
            let _ := findView(xs, 2)
            let _ := findMut(mut xs, 2)
            var ms := xs.asMutSlice()
            let _ := findInIterMut(mut ms, 2)
        }
        """
        _ = try SoundnessTestSupport.compileAndVerifyIR(source)
    }

    func testNEG_tryRejectsLocalNonCopyableMismatchedAndLaborious() {
        // !Escapable(T)
        SoundnessTestSupport.assertCompileError("""
        fn bad(x: view Int) -> Result<Int, String> {
            let r: Result<view Int, String> := Ok(x)
            let _ := try r
            return Ok(0)
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("local") || msg.localizedCaseInsensitiveContains("escapable"), msg)
        }

        // Non-copyable addressable place `try slot`
        SoundnessTestSupport.assertCompileError("""
        struct NonCopy { id: Int, deinit {} }
        fn bad() -> Result<Int, String> {
            let slot: Result<NonCopy, String> := Ok(NonCopy(id: 1))
            let _ := try slot
            return Ok(0)
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("copy") || msg.localizedCaseInsensitiveContains("move"), msg)
        }

        // Mismatched error type E
        SoundnessTestSupport.assertCompileError("""
        fn bad() -> Result<Int, Int> {
            let r: Result<Int, String> := Err("bad")
            return Ok(try r)
        }
        fn main() {}
        """) { err in
            guard case .tryErrorTypeMismatch = err.kind else {
                return XCTFail("Expected tryErrorTypeMismatch, got \(err)")
            }
        }

        // `try` in non-Result function
        SoundnessTestSupport.assertCompileError("""
        fn bad() -> Int {
            let r: Result<Int, String> := Ok(1)
            return try r
        }
        fn main() {}
        """) { err in
            guard case .tryOutsideResultFunction = err.kind else {
                return XCTFail("Expected tryOutsideResultFunction, got \(err)")
            }
        }

        // `try` under @strictness(laborious)
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Pure)
        fn bad(r: Result<Int, String>) -> Result<Int, String> {
            return Ok(try r)
        }
        fn main() {}
        """, strictness: .laborious) { err in
            XCTAssertEqual(err.kind, .strictnessTryForbidden)
        }

        // Returning borrowed item from temporary
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Contained)
        fn makeTemp() -> Array<Int> = [1, 2, 3]
        @lifetime(immortal)
        fn bad() -> Optional<view Int> {
            for view item in makeTemp() {
                return Some(item)
            }
            return None
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }
    }

    // MARK: - 2. `try` & early `return` inside `synchronized object`

    func testRUN_synchronizedObjectEarlyExitsUnlockMonitorExactlyOnce() async throws {
        let source = """
        open std.convert { intToString }
        struct Box { v: Int }
        struct DropLog {
            tag: String
            deinit { println("dl:" ++ self.tag) }
        }

        @sideEffects(IO.Console)
        synchronized object Vault {
            var total: Int := 0

            isolated fn checkPositive(v: Int) -> Result<Int, String> {
                if v < 0 { return Err("neg") }
                return Ok(v)
            }

            public mutating fn addChecked(v: Int) -> Result<Int, String> {
                let _g := DropLog(tag: "add")
                let okVal := try self.checkPositive(v)
                var arr := [Box(v: 1), Box(v: okVal), Box(v: 3)]
                for mut elem in arr {
                    let _inner := DropLog(tag: "loop")
                    if elem.v == 5 {
                        return Ok(self.total)
                    }
                    elem.v := elem.v + 1
                }
                self.total := self.total + okVal
                return Ok(self.total)
            }

            public fn read() -> Int = self.total
        }

        fn worker(v: sync mut ptr Vault, n: Int) -> Int {
            match v.addChecked(n) {
                Ok(t) => { return t }
                Err(_) => { return -1 }
            }
        }

        fn main() {
            let v := Vault()
            match v.addChecked(-1) {
                Err(e) => { println("e:" ++ e) }
                Ok(_) => { println("bad") }
            }
            let h := std.threads.launch(invocation worker(v, 5))
            let _ := std.threads.join(take h)
            match v.addChecked(7) {
                Ok(t) => { println("final:" ++ intToString(t)) }
                Err(_) => { println("bad") }
            }
            println("read:" ++ intToString(v.read()))
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertTrue(res.stdout.contains("dl:add\ne:neg\n"), "got: \(res.stdout)")
        XCTAssertTrue(res.stdout.contains("final:7\nread:7\n"), "got: \(res.stdout)")
    }

    func testNEG_synchronizedObjectForbiddenCallsAndDeclarations() {
        // Calling another sync ptr inside synchronized object
        SoundnessTestSupport.assertCompileError("""
        synchronized object Other { public fn get() -> Int = 1 }
        synchronized object Outer {
            public fn bad(o: sync const ptr Other) -> Int = o.get()
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }

        // @sideEffects(Pure) on synchronized object
        SoundnessTestSupport.assertCompileError("""
        @sideEffects(Pure)
        synchronized object Bad { public fn f() -> Int = 1 }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError = err.kind else {
                return XCTFail("Expected synchronizedObjectError, got \(err)")
            }
        }

        // @lifetime on synchronized object method
        SoundnessTestSupport.assertCompileError("""
        synchronized object Bad {
            @lifetime(self)
            public fn f(x: view Int) -> view Int = x
        }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError = err.kind else {
                return XCTFail("Expected synchronizedObjectError, got \(err)")
            }
        }

        // deinit on synchronized object
        SoundnessTestSupport.assertCompileError("""
        synchronized object Bad {
            deinit {}
        }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError = err.kind else {
                return XCTFail("Expected synchronizedObjectError, got \(err)")
            }
        }

        // private member on synchronized object
        SoundnessTestSupport.assertCompileError("""
        synchronized object Bad {
            private var x: Int := 0
        }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError = err.kind else {
                return XCTFail("Expected synchronizedObjectError, got \(err)")
            }
        }
    }

    // MARK: - 3. `init` definite initialization & `deinit` ordering/effects

    func testRUN_initBranchingDeinitBeforeFieldsAndGuardBeforeUnlock() async throws {
        let source = """
        open std.convert { intToString }
        struct Field {
            id: Int
            deinit { println("f:" ++ intToString(self.id)) }
        }

        object Pair {
            let a: Field
            let b: Field

            public fn init(flag: Bool) {
                if flag {
                    self.a := Field(id: 1)
                    self.b := Field(id: 2)
                } else {
                    self.a := Field(id: 3)
                    self.b := Field(id: 4)
                }
            }

            deinit {
                println("obj_deinit")
            }
        }

        local object Guard<local? T> {
            let borrowed: T
            let tag: String
            public fn init(borrowed: T, tag: String) {
                self.borrowed := borrowed
                self.tag := tag
            }
            deinit {
                println("g:" ++ self.tag)
            }
        }

        fn exitGuard(xs: mut Array<Int>, stop: Bool) -> Result<Int, String> {
            var i := 0
            while i < 3 {
                let g := Guard<mut Int>(mut xs.atMut(i), "i" ++ intToString(i))
                if stop and i == 1 {
                    return Err("stop")
                }
                if i == 0 {
                    i := i + 1
                    continue
                }
                i := i + 1
                break
            }
            return Ok(xs.count())
        }

        fn main() {
            {
                let _p := Pair(true)
            }
            var xs := [10, 20, 30]
            match exitGuard(mut xs, true) {
                Err(e) => { println("err:" ++ e) }
                Ok(_) => { println("bad") }
            }
            xs.add(40)
            match exitGuard(mut xs, false) {
                Ok(n) => { println("ok:" ++ intToString(n)) }
                Err(_) => { println("bad") }
            }
            xs.add(50)
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "obj_deinit\nf:2\nf:1\ng:i0\ng:i1\nerr:stop\ng:i0\ng:i1\nok:4\n")
    }

    func testNEG_initDeinitForwardStructAndWildcardEffectHoles() {
        // `try` inside `fn init`
        SoundnessTestSupport.assertCompileError("""
        object Bad {
            let x: Int
            public fn init(r: Result<Int, String>) {
                self.x := try r
            }
        }
        fn main() {}
        """) { err in
            guard case .tryOutsideResultFunction = err.kind else {
                return XCTFail("Expected tryOutsideResultFunction, got \(err)")
            }
        }

        // Reading self before all fields initialized
        SoundnessTestSupport.assertCompileError("""
        object Bad {
            let a: Int
            let b: Int
            public fn init() {
                self.a := 1
                let _ := self.b
                self.b := 2
            }
        }
        fn main() {}
        """) { err in
            guard case .uninitializedField = err.kind else {
                return XCTFail("Expected uninitializedField, got \(err)")
            }
        }

        // Double assigning let field (even with default initializer)
        SoundnessTestSupport.assertCompileError("""
        object Bad {
            let a: Int := 0
            public fn init() {
                self.a := 1
                self.a := 2
            }
        }
        fn main() {}
        """) { err in
            guard case .cannotAssignToImmutableField = err.kind else {
                return XCTFail("Expected cannotAssignToImmutableField, got \(err)")
            }
        }

        // Regression: double assigning let field after loop with `break`
        SoundnessTestSupport.assertCompileError("""
        object Bad {
            let a: Int
            public fn init(flag: Bool) {
                var i := 0
                while i < 2 {
                    if flag {
                        self.a := 1
                        break
                    }
                    i := i + 1
                }
                self.a := 2
            }
        }
        fn main() {}
        """) { err in
            guard case .cannotAssignToImmutableField = err.kind else {
                return XCTFail("Expected cannotAssignToImmutableField, got \(err)")
            }
        }

        // Early return with uninitialized field
        SoundnessTestSupport.assertCompileError("""
        object Bad {
            let a: Int
            public fn init(flag: Bool) {
                if flag { return }
                self.a := 1
            }
        }
        fn main() {}
        """) { err in
            guard case .uninitializedField = err.kind else {
                return XCTFail("Expected uninitializedField, got \(err)")
            }
        }

        // deinit with @sideEffects(Pure)
        SoundnessTestSupport.assertParseError("""
        object Bad {
            @sideEffects(Pure)
            deinit {}
        }
        fn main() {}
        """, messageContaining: "Pure")

        // struct deinit with @sideEffects(...)
        SoundnessTestSupport.assertParseError("""
        struct Bad {
            x: Int
            @sideEffects(Contained)
            deinit {}
        }
        fn main() {}
        """, messageContaining: "struct")

        // Regression: forward-declared struct deinit effects checked in narrowed @sideEffects(Contained)
        SoundnessTestSupport.assertCompileError("""
        open std.convert { intToString }
        @sideEffects(Contained)
        fn bad() {
            let s := Loud(id: 1)
            let _ := s.id
        }
        struct Loud {
            id: Int
            deinit { println("loud:" ++ intToString(self.id)) }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }

        // Regression: `let _ := Loud(...)` inside narrowed @sideEffects(Contained)
        SoundnessTestSupport.assertCompileError("""
        open std.convert { intToString }
        struct Loud {
            id: Int
            deinit { println("loud:" ++ intToString(self.id)) }
        }
        @sideEffects(Contained)
        fn bad() {
            let _ := Loud(id: 1)
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }

        // Regression: unmoved `take` param drop-site effect check in narrowed @sideEffects(Contained)
        SoundnessTestSupport.assertCompileError("""
        open std.convert { intToString }
        struct Loud {
            id: Int
            deinit { println("loud:" ++ intToString(self.id)) }
        }
        @sideEffects(Contained)
        fn bad(take p: single const ptr Loud) {}
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                return XCTFail("Expected sideEffectNotPermitted, got \(err)")
            }
        }
    }

    // MARK: - 4. Channel & handle teardown on `try` unwind

    func testRUN_channelSenderDropOnTryUnwindWakesPeerAndDrainsFifo() async throws {
        let source = """
        open std.convert { intToString }
        open std.channels { oneshot, channel, mpsc }

        struct Item {
            id: Int
            deinit { println("drain:" ++ intToString(self.id)) }
        }

        fn failAfter(flag: Bool) -> Result<Int, String> {
            if flag { return Err("unwind") }
            return Ok(1)
        }

        fn sendAndUnwind(take tx: single mut ptr channel.Sender<Item>) -> Result<Int, String> {
            let _ := tx.trySend(Item(id: 1))
            let _ := tx.trySend(Item(id: 2))
            let _ := try failAfter(true)
            return Ok(0)
        }

        fn main() {
            let (tx, rx) := channel.bounded<Item>(4)
            match sendAndUnwind(take tx) {
                Err(e) => { println("err:" ++ e) }
                Ok(_) => { println("bad") }
            }
            // Sender dropped during try unwind; receiver drains remaining buffered items FIFO and observes Closed.
            channel.closeReceiver(take rx)
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "err:unwind\ndrain:1\ndrain:2\n")
    }

    func testNEG_useAfterTakeAcrossConditionalTry() {
        SoundnessTestSupport.assertCompileError("""
        open std.channels { channel }
        fn consume(take tx: single mut ptr channel.Sender<Int>) {}
        fn step(flag: Bool) -> Result<Int, String> {
            let (tx, _rx) := channel.bounded<Int>(1)
            if flag {
                consume(take tx)
                let _ := try (Result<Int, String>.Err("boom"))
            }
            let _ := tx.isClosed()
            return Ok(0)
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("moved"), msg)
        }
    }
}
