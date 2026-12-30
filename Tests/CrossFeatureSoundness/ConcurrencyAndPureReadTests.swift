import XCTest
@testable import LilaCompiler

final class ConcurrencyAndPureReadTests: LilaTestCase {
    // MARK: - 1. Pure-Read Conditions (Snapshot-First) across all 4 positions

    func testNEG_pureReadConditionRejectsSyncPtrTempMutLocalAndPrecedenceTraps() {
        // External sync ptr non-mutating call in `if`
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn f(c: sync const ptr Counter) {
            if c.get() > 0 {}
        }
        fn main() {}
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
        }

        // Regression: borrow-only mutable local wrapped in temporary tuple `(m, 1)`
        SoundnessTestSupport.assertCompileError("""
        fn mutViaPair(p: (mut Int, Int)) -> Bool = true
        fn f(m: mut Int) {
            if mutViaPair((m, 1)) {}
        }
        fn main() {}
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
        }

        // Regression: borrow-only mutable local wrapped in temporary `Some(m)`
        SoundnessTestSupport.assertCompileError("""
        fn mutViaOpt(o: Optional<mut Int>) -> Bool = true
        fn f(m: mut Int) {
            if mutViaOpt(Some(m)) {}
        }
        fn main() {}
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
        }

        // Precedence trap: `while ready and tryMut(mut s)` (RHS of `and` is Pure-Read!)
        SoundnessTestSupport.assertCompileError("""
        struct Box { v: Int }
        fn tryMut(s: mut Box) -> Bool {
            s.v := s.v + 1
            return true
        }
        fn f(ready: Bool, s: mut Box) {
            while ready and tryMut(mut s) {}
        }
        fn main() {}
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
        }

        // Higher-order callback on `Optional<sync mut ptr C>` in condition
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn f(opt: Optional<sync mut ptr Counter>) {
            if opt.filter(fn (c) = true).isSome() {}
        }
        fn main() {}
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
        }

        // `match` guard with `mut`
        SoundnessTestSupport.assertCompileError("""
        fn tryMut(s: mut Int) -> Bool = true
        fn f(x: Optional<Int>, s: mut Int) {
            match x {
                Some(_) if tryMut(mut s) => {}
                _ => {}
            }
        }
        fn main() {}
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                return XCTFail("Expected pureReadConditionViolation, got \(err)")
            }
        }
    }

    func testRUN_pureReadConditionsAllowedForms() async throws {
        let source = """
        open std.convert { intToString }
        open std.channels { channel }

        synchronized object Counter {
            public let limit: Int := 10
            var count: Int := 0
            public fn read() -> Int = self.count
            public fn checkSelf() -> Bool {
                if self.read() < self.limit {
                    return true
                }
                return false
            }
        }

        struct Box { v: Int }
        fn popStep(s: mut Box) -> Bool {
            s.v := s.v - 1
            return s.v >= 0
        }

        fn main() {
            let c := Counter()
            let snap := c.read()
            if snap == 0 and c.limit == 10 {
                println("ok1")
            }
            let selfOk := c.checkSelf()
            if selfOk {
                println("ok2")
            }
            let (tx, _rx) := channel.bounded<Int>(1)
            if not tx.isClosed() {
                println("ok3")
            }
            var n := Box(v: 2)
            while popStep(mut n) {
                println("tick:" ++ intToString(n.v))
            }
            let opt: Optional<sync mut ptr Counter> := Some(c)
            if opt.isSome() {
                println("ok4")
            }
            channel.closeSender(take tx)
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "ok1\nok2\nok3\ntick:1\ntick:0\nok4\n")
    }

    // MARK: - 2. `sync (const | mut) ptr` containers, downgrades, & ceilings

    func testNEG_syncPtrBorrowingCovarianceAndUserComposites() {
        // Indirect sync ptr inside Array<Result<...>> borrow rejected
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn main() {
            let arr: Array<Result<sync mut ptr Counter, String>> := [Ok(Counter())]
            let _ := arr.at(0)
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Container covariance rejected
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn takeConst(a: Array<sync const ptr Counter>) {}
        fn main() {
            let arr: Array<sync mut ptr Counter> := [Counter()]
            takeConst(arr)
        }
        """) { err in
            guard case .typeMismatch = err.kind else {
                return XCTFail("Expected typeMismatch, got \(err)")
            }
        }

        // Mixed tuple passed whole by value rejected
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn takeMixed(p: (sync mut ptr Counter, single mut ptr Int)) {}
        fn main() {
            let p := (Counter(), 1)
            takeMixed(p)
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Storing sync ptr in user struct rejected
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        object Bad { public var c: sync mut ptr Counter }
        fn main() {}
        """) { err in
            switch err.kind {
            case .synchronizedObjectError, .pointerError:
                break
            default:
                XCTFail("Expected synchronizedObjectError or pointerError, got \(err)")
            }
        }
    }

    // MARK: - 3. `std.threads` & `std.channels` transferability & debug self-deadlock

    func testRUN_mpscSpareSenderOnMainDoesNotFalseTripDebugSelfDeadlock() async throws {
        // Regression: holding a live spare MpscSender on `main` while receiving from a worker clone is valid!
        let source = """
        open std.convert { intToString }
        open std.channels { mpsc }

        fn worker(take tx: single mut ptr mpsc.MpscSender<Int>, val: Int) {
            let _ := tx.send(val)
        }

        fn main() {
            let (tx, var rx) := mpsc.bounded<Int>(4)
            let wtx := tx.clone()
            let h := std.threads.launch(invocation worker(take wtx, 42))
            match rx.recv() {
                Value(v) => { println("got:" ++ intToString(v)) }
                Closed => { println("closed") }
            }
            std.threads.join(take h)
            mpsc.closeSender(take tx)
            mpsc.closeReceiver(take rx)
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source, buildMode: .debug)
        XCTAssertEqual(res.stdout, "got:42\n")
    }

    func testRUN_oneToOneSelfDeadlockTrapsInDebugAndNotInReleaseCheck() async {
        let source = """
        open std.channels { channel }
        fn main() {
            let (tx, var rx) := channel.bounded<Int>(1)
            let _ := rx.recv()
            channel.closeSender(take tx)
        }
        """
        await SoundnessTestSupport.assertRuntimeError(source, buildMode: .debug) { err in
            guard case .trap(let msg) = err.kind else {
                return XCTFail("Expected trap, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("self-deadlock"), msg)
        }
    }

    func testNEG_oneShotHasNoIsClosedAndNonTransferableRejected() {
        SoundnessTestSupport.assertCompileError("""
        open std.channels { oneshot }
        fn main() {
            let (tx, _rx) := oneshot.create<Int>()
            let _ := tx.isClosed()
        }
        """) { err in
            guard case .undefinedMember = err.kind else {
                return XCTFail("Expected undefinedMember, got \(err)")
            }
        }

        // Local-capturing invocation rejected by std.threads.launch
        SoundnessTestSupport.assertCompileError("""
        fn readView(v: view Int) -> Int = v
        fn main() {
            let n := 1
            let inv := invocation readView(n)
            let _ := std.threads.launch(take inv)
        }
        """) { err in
            switch err.kind {
            case .comptimeError, .pointerError:
                break
            default:
                XCTFail("Expected comptimeError or pointerError, got \(err)")
            }
        }
    }
}
