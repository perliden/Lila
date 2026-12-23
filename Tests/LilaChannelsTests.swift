import XCTest
@testable import LilaCompiler

final class LilaChannelsTests: XCTestCase {
    private func run(_ source: String, buildMode: LilaBuildMode = .debug) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source, buildMode: buildMode)
    }

    private func assertCompileError(
        _ source: String,
        matching check: (LilaCompileError) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError, check(compileError) else {
                XCTFail("Unexpected compile error: \(error)", file: file, line: line)
                return
            }
            XCTAssertNotNil(compileError.span, "Expected diagnostic span, got \(compileError)", file: file, line: line)
        }
    }

    private func assertRuntimeTrap(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let runtimeError = error as? LilaRuntimeError,
                  case .trap = runtimeError.kind else {
                XCTFail("Expected runtime trap, got \(error)", file: file, line: line)
                return
            }
        }
    }

    private let channelsImports = """
    open std.channels {
        oneshot, channel, mpsc,
        SendResult, TrySendResult, RecvResult, TryRecvResult,
        OneShotSender, OneShotReceiver,
        Sender, Receiver,
        MpscSender, MpscReceiver
    }
    """ + "\n"

    // MARK: - Basic Channel Semantics

    func testBoundedChannelSendReceiveTryOperationsAndDrain() async throws {
        let source = channelsImports + """
        fn main() {
            let (tx, rx) := channel.bounded<Int>(2)
            let first := tx.trySend(1)
            if not first.isSent() or first.isFull() or first.isDisconnected() {
                println("bad-send-state")
            }
            let second := tx.trySend(2)
            if not second.isSent() {
                println("bad-second")
            }
            let full := tx.trySend(3)
            match full {
                TrySendResult.Full(v) => { println(v) }
                _ => { println("bad-full") }
            }
            match rx.tryRecv() {
                TryRecvResult.Value(v) => { println(v) }
                _ => { println("bad-recv1") }
            }
            match rx.tryRecv() {
                TryRecvResult.Value(v) => { println(v) }
                _ => { println("bad-recv2") }
            }
            match rx.tryRecv() {
                TryRecvResult.Empty => { println("empty") }
                _ => { println("bad-empty") }
            }
            let _ := tx.send(4)
            channel.closeSender(take tx)
            println(rx.isClosed())
            match rx.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("bad-drain") }
            }
            match rx.recv() {
                RecvResult.Closed => { println("drained-closed") }
                RecvResult.Value(v) => { println(v) }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "3\n1\n2\nempty\ntrue\n4\ndrained-closed\n")
    }

    func testPayloadRecoveryAndFifoReceiverDrainCleanup() async throws {
        let source = channelsImports + """
        struct WorkItem {
            id: Int
            deinit { println(self.id) }
        }
        fn main() {
            let (tx, rx) := channel.bounded<single mut ptr WorkItem>(1)
            let first: single mut ptr WorkItem := WorkItem(id: 10)
            let _ := tx.trySend(take first)
            let item: single mut ptr WorkItem := WorkItem(id: 11)
            match tx.trySend(take item) {
                TrySendResult.Full(j) => { println(j.id) }
                _ => { println("bad-full") }
            }
            println("--receiver-drop--")
            let (tx2, rx2) := channel.bounded<single mut ptr WorkItem>(4)
            let a: single mut ptr WorkItem := WorkItem(id: 1)
            let b: single mut ptr WorkItem := WorkItem(id: 2)
            let c: single mut ptr WorkItem := WorkItem(id: 3)
            let _ := tx2.trySend(take a)
            let _ := tx2.trySend(take b)
            let _ := tx2.trySend(take c)
            channel.closeReceiver(take rx2)
            println("--after-close--")
            let recovered: single mut ptr WorkItem := WorkItem(id: 4)
            match tx2.send(take recovered) {
                SendResult.Disconnected(j) => { println(j.id) }
                _ => { println("bad-disconnected") }
            }
            println("--end--")
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "11\n11\n--receiver-drop--\n1\n2\n3\n--after-close--\n4\n4\n--end--\n10\n"
        )
    }

    func testOneShotRequestReplyAndUnreadCleanup() async throws {
        let source = channelsImports + """
        struct WorkItem {
            id: Int
            deinit { println(self.id) }
        }
        fn main() {
            {
                let (tx, rx) := oneshot.create<Int>()
                match rx.tryRecv() {
                    TryRecvResult.Empty => { println("empty") }
                    _ => { println("bad-empty") }
                }
                let _ := oneshot.send(take tx, 41)
                match rx.tryRecv() {
                    TryRecvResult.Value(v) => { println(v) }
                    _ => { println("bad-value") }
                }
                match rx.tryRecv() {
                    TryRecvResult.Closed => { println("spent-closed") }
                    _ => { println("bad-spent") }
                }
            }
            {
                let (tx, rx) := oneshot.create<single mut ptr WorkItem>()
                let item: single mut ptr WorkItem := WorkItem(id: 9)
                let _ := oneshot.send(take tx, take item)
                println("drop-rx")
            }
            println("--unblock--")
            let h := startBlockedReceiver()
            println(std.threads.join(take h))
        }
        fn blockedRecv(take rx: single mut ptr OneShotReceiver<Int>) -> Int {
            match oneshot.recv(take rx) {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("unblocked-closed") }
            }
            return 0
        }
        fn startBlockedReceiver() -> single const ptr LiThreadHandle<Int> {
            let (tx, rx) := oneshot.create<Int>()
            return std.threads.launch(invocation blockedRecv(take rx))
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "empty\n41\nspent-closed\ndrop-rx\n9\n--unblock--\nunblocked-closed\n0\n"
        )
    }

    func testMpscSplitAndCloneCloseLifecycle() async throws {
        let source = channelsImports + """
        fn main() {
            let (tx, rx) := mpsc.bounded<Int>(4)
            let empty := mpsc.split(take tx, 0)
            println(empty.count())
            println(rx.isClosed())
            match rx.tryRecv() {
                TryRecvResult.Closed => { println("closed0") }
                _ => { println("bad0") }
            }
            let (tx1, rx1) := mpsc.bounded<Int>(4)
            var one := mpsc.split(take tx1, 1)
            println(one.count())
            let s := one.remove(0)
            let _ := s.send(7)
            match rx1.tryRecv() {
                TryRecvResult.Value(v) => { println(v) }
                _ => { println("bad1") }
            }
            mpsc.closeSender(take s)
            println(rx1.isClosed())
            let (tx2, rx2) := mpsc.bounded<Int>(4)
            let clone := tx2.clone()
            println(rx2.isClosed())
            mpsc.closeSender(take tx2)
            println(rx2.isClosed())
            mpsc.closeSender(take clone)
            println(rx2.isClosed())
        }
        """
        try await assertEqualAsync(try await run(source), "0\ntrue\nclosed0\n1\n7\ntrue\nfalse\nfalse\ntrue\n")
    }

    func testRendezvousTrySemanticsAndBoundsTraps() async throws {
        let source = channelsImports + """
        fn main() {
            let (tx, rx) := channel.rendezvous<single mut ptr Job>()
            let job: single mut ptr Job := Job(id: 3)
            match tx.trySend(take job) {
                TrySendResult.Full(j) => { println(j.id) }
                _ => { println("bad-full") }
            }
            match rx.tryRecv() {
                TryRecvResult.Empty => { println("empty") }
                _ => { println("bad-empty") }
            }
        }
        struct Job { id: Int }
        """
        try await assertEqualAsync(try await run(source), "3\nempty\n")

        await assertRuntimeTrap(channelsImports + "fn main() { let _ := channel.bounded<Int>(-1) }")
        await assertRuntimeTrap(channelsImports + "fn main() { let _ := mpsc.bounded<Int>(-1) }")
        await assertRuntimeTrap(channelsImports + """
        fn main() {
            let (tx, rx) := mpsc.bounded<Int>(1)
            let _ := mpsc.split(take tx, -1)
        }
        """)
    }

    // MARK: - Type System, Effects & Diagnostics

    func testTransferabilityPermittedAndRejectedTypes() async throws {
        let permitted = channelsImports + """
        struct Job { id: Int }
        struct Config { n: Int }
        @sideEffects(Contained)
        synchronized object Counter { isolated var v: Int := 0 }
        @sideEffects(Pure) fn addOne(x: Int) -> Int = x + 1
        fn main() {
            let (a, b) := channel.bounded<Int>(4)
            let (c, d) := channel.bounded<single mut ptr Job>(4)
            let (e, f) := channel.bounded<multiple const ptr Config>(4)
            let (g, h) := channel.bounded<sync mut ptr Counter>(4)
            let (i, j) := channel.bounded<@sideEffects(Pure) (Int) -> Int>(4)
            let (k, l) := channel.bounded<(Int, String)>(4)
            println("ok")
        }
        """
        try await assertEqualAsync(try await run(permitted), "ok\n")

        let rejectedSources: [String] = [
            channelsImports + "fn main() { let _ := channel.bounded<view Int>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<local Slice<Int>>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<single const ptr Invocation<Int>>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<single const ptr LiThreadHandle<Int>>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<single const ptr @sideEffects(Pure) (Int) -> Int>(4) }",
            channelsImports + """
            fn main() { let _ := channel.bounded<@sideEffects(Globals) () -> Int>(4) }
            """,
            channelsImports + """
            var g: Int := 0
            struct Bad { deinit { g := 1 } }
            fn main() { let _ := channel.bounded<Bad>(4) }
            """,
            channelsImports + """
            var g: Int := 0
            struct Bad { deinit { g := 1 } }
            struct Wrap { inner: Bad }
            fn main() { let _ := channel.bounded<Wrap>(4) }
            """,
            channelsImports + """
            var g: Int := 0
            struct Bad { deinit { g := 1 } }
            union Wrap = | Holding(b: Bad) | Empty
            fn main() { let _ := channel.bounded<Wrap>(4) }
            """,
            """
            isolated object Iso { var v: Int := 0 }
            open std.channels { channel }
            fn main() { let _ := channel.bounded<Iso>(4) }
            """
        ]
        for source in rejectedSources {
            await assertCompileError(source) { err in
                switch err.kind {
                case .pointerError(let msg), .comptimeError(let msg):
                    return msg.contains("cannot cross threads")
                default:
                    return false
                }
            }
        }
    }

    func testSharedTransferabilityInThreadsLaunch() async throws {
        await assertCompileError("""
        var g: Int := 0
        struct Bad { v: Int, deinit { g := 1 } }
        fn worker(take b: single const ptr Bad) -> single const ptr Bad { return take b }
        fn main() {
            let b: single const ptr Bad := Bad(v: 1)
            let h := std.threads.launch(invocation worker(take b))
            let _ := std.threads.join(take h)
        }
        """) { err in
            switch err.kind {
            case .pointerError(let msg), .comptimeError(let msg):
                return msg.contains("cannot cross threads")
            default:
                return false
            }
        }
    }

    func testEndpointEqualityPrintingAndEffectsRejections() async throws {
        await assertCompileError(channelsImports + """
        fn main() {
            let (tx, rx) := channel.bounded<Int>(1)
            if tx == tx { println("eq") }
        }
        """) { err in
            guard case .typeMismatch(let expected, _) = err.kind else { return false }
            return expected.contains("channel endpoint equality")
        }
        await assertCompileError(channelsImports + """
        struct Holder { tx: single mut ptr Sender<Int> }
        fn main() {
            let (tx, rx) := channel.bounded<Int>(1)
            let h := Holder(tx: take tx)
            if h == h { println("eq") }
        }
        """) { err in
            guard case .typeMismatch(let expected, _) = err.kind else { return false }
            return expected.contains("channel endpoint equality")
        }
        await assertCompileError(channelsImports + """
        fn main() {
            let (tx, rx) := channel.bounded<Int>(1)
            println(tx)
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else { return false }
            return msg.contains("marker mismatch")
        }
        await assertCompileError(channelsImports + """
        @sideEffects(Contained)
        fn bad(take tx: single mut ptr Sender<Int>) { let _ := tx.send(1) }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else { return false }
            return req.contains("Channels.Send") && allowed == "Contained"
        }
        await assertCompileError(channelsImports + """
        @sideEffects(Outside)
        fn bad() { let _ := channel.bounded<Int>(1) }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else { return false }
            return req == "Channels" && allowed == "Outside"
        }
        await assertCompileError(channelsImports + """
        @sideEffects(Pure)
        fn bad() { let _ := channel.bounded<Int>(1) }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else { return false }
            return true
        }
        await assertCompileError(channelsImports + """
        @sideEffects(Contained)
        synchronized object Monitor {
            isolated var v: Int := 0
            public fn poll(take tx: single mut ptr Sender<Int>) {
                let _ := tx.trySend(1)
            }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else { return false }
            return req.contains("Channels.Send") && allowed == "Contained"
        }
        await assertCompileError(channelsImports + """
        fn main() {
            let (tx, rx) := channel.bounded<Int>(1)
            if tx.trySend(1).isSent() { println("bad") }
        }
        """) { err in
            guard case .pureReadConditionViolation(let msg) = err.kind else { return false }
            return msg.contains("trySend")
        }

        await assertCompileError(channelsImports + """
        @sideEffects(Channels.Send)
        fn bad(take tx: single mut ptr Sender<Int>) {
            let _ := tx.send(1)
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else { return false }
            return req.contains("Channels.Send") && allowed == "Channels.Send"
        }
        await assertCompileError(channelsImports + """
        @sideEffects(Channels)
        synchronized object Monitor {
            isolated var v: Int := 0
            public fn wait(take rx: single mut ptr Receiver<Int>) {
                let _ := rx.recv()
            }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else { return false }
            return req.contains("Channels.Recv") && allowed == "Channels"
        }
        await assertCompileError(channelsImports + """
        @sideEffects(Pure)
        fn bad(take tx: single mut ptr Sender<Int>) {}
        fn main() {}
        """) { err in
            guard case .pureViolation(let reason) = err.kind else { return false }
            return reason.contains("cannot take ownership")
        }
        await assertCompileError(channelsImports + """
        fn main() {
            comptime {
                let (tx, rx) := channel.bounded<Int>(1)
            }
        }
        """) { err in
            guard case .comptimeUnsupportedOperation = err.kind else { return false }
            return true
        }

        let validEffects = channelsImports + """
        @sideEffects(Channels.Send)
        fn poll(take tx: single mut ptr Sender<Int>) -> Bool {
            let s := tx.trySend(1)
            if not s.isSent() and not tx.isClosed() { return false }
            return true
        }
        @sideEffects(Channels.Send)
        synchronized object Monitor {
            isolated var v: Int := 0
            public fn poll(take tx: single mut ptr Sender<Int>) -> Bool {
                let s := tx.trySend(2)
                if not s.isSent() and not tx.isClosed() { return false }
                return true
            }
        }
        fn main() {
            let (tx, rx) := channel.bounded<Int>(2)
            println(poll(take tx))
            let (tx2, rx2) := channel.bounded<Int>(2)
            let m := Monitor()
            println(m.poll(take tx2))
        }
        """
        try await assertEqualAsync(try await run(validEffects), "true\ntrue\n")
    }

    // MARK: - Concurrency, Debug Checks & Cancellation

    func testDebugSelfDeadlockAndTransferClearingNoFalsePositive() async throws {
        await assertRuntimeTrap(channelsImports + """
        fn main() {
            let (tx, rx) := channel.rendezvous<Int>()
            let _ := tx.send(1)
        }
        """)
        await assertRuntimeTrap(channelsImports + """
        fn main() {
            let (tx, rx) := oneshot.create<Int>()
            let _ := oneshot.recv(take rx)
        }
        """)

        let noFalsePositive = channelsImports + """
        fn consume(take rx: single mut ptr Receiver<Int>) -> Int {
            match rx.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("closed") }
            }
            return 0
        }
        fn main() {
            let (tx, rx) := channel.bounded<Int>(1)
            let _ := tx.trySend(1)
            let h := std.threads.launch(invocation consume(take rx))
            let _ := tx.send(2)
            std.threads.join(take h)
            println("sent2")
        }
        """
        try await assertEqualAsync(try await run(noFalsePositive), "1\nsent2\n")
    }

    func testCooperativeCancellationUnblocksParkedWaiters() async throws {
        let receiverSource = channelsImports + """
        fn waitForever(take rx: single mut ptr Receiver<Int>) -> Int {
            match rx.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("closed") }
            }
            return 0
        }
        fn failWorker() -> Int {
            panic("channel-cancel")
            return 0
        }
        fn main() {
            let (tx, rx) := channel.bounded<Int>(1)
            let h1 := std.threads.launch(invocation waitForever(take rx))
            let h2 := std.threads.launch(invocation failWorker())
            std.threads.join(take h2)
            std.threads.join(take h1)
        }
        """
        let senderSource = channelsImports + """
        fn waitForeverSend(take tx: single mut ptr Sender<Int>) -> Int {
            match tx.send(1) {
                SendResult.Sent => { println("sent") }
                SendResult.Disconnected(v) => { println(v) }
            }
            return 0
        }
        fn failWorker() -> Int {
            panic("channel-cancel")
            return 0
        }
        fn main() {
            let (tx, rx) := channel.rendezvous<Int>()
            let h1 := std.threads.launch(invocation waitForeverSend(take tx))
            let h2 := std.threads.launch(invocation failWorker())
            std.threads.join(take h2)
            std.threads.join(take h1)
        }
        """
        let oneShotSource = channelsImports + """
        fn waitForeverRecv(take rx: single mut ptr OneShotReceiver<Int>) -> Int {
            match oneshot.recv(take rx) {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("closed") }
            }
            return 0
        }
        fn failWorker() -> Int {
            panic("channel-cancel")
            return 0
        }
        fn main() {
            let (tx, rx) := oneshot.create<Int>()
            let h1 := std.threads.launch(invocation waitForeverRecv(take rx))
            let h2 := std.threads.launch(invocation failWorker())
            std.threads.join(take h2)
            std.threads.join(take h1)
        }
        """
        for source in [receiverSource, senderSource, oneShotSource] {
            await assertThrowsAsync(try await run(source)) { error in
                guard let typedErr = error as? LilaRuntimeError,
                      case .threadError(_, let message) = typedErr.kind else {
                    XCTFail("Expected threadError, got \(error)")
                    return
                }
                XCTAssertTrue(message.contains("channel-cancel"))
            }
        }
    }

    func testMpscFifoWakeupAndReceiverDropWakesBlockedSenders() async throws {
        let source = channelsImports + """
        fn sendValue(take tx: single mut ptr MpscSender<Int>, value: Int) -> Int {
            match tx.send(value) {
                SendResult.Sent => { return 0 }
                SendResult.Disconnected(v) => { return v }
            }
        }
        fn main() {
            let (tx, rx) := mpsc.bounded<Int>(1)
            let c1 := tx.clone()
            let c2 := tx.clone()
            let _ := tx.trySend(0)
            let h1 := std.threads.launch(invocation sendValue(take tx, 1))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            let h2 := std.threads.launch(invocation sendValue(take c1, 2))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            let h3 := std.threads.launch(invocation sendValue(take c2, 3))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            match rx.tryRecv() {
                TryRecvResult.Value(v) => { println(v) }
                _ => { println("bad-first") }
            }
            match rx.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("bad-recv2") }
            }
            match rx.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("bad-recv3") }
            }
            match rx.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("bad-recv4") }
            }
            println(std.threads.join(take h1))
            println(std.threads.join(take h2))
            println(std.threads.join(take h3))
            match rx.tryRecv() {
                TryRecvResult.Closed => { println("closed") }
                _ => { println("bad-closed") }
            }

            let (txb, rxb) := mpsc.bounded<Int>(1)
            let d1 := txb.clone()
            let d2 := txb.clone()
            let _ := txb.trySend(0)
            let b1 := std.threads.launch(invocation sendValue(take txb, 4))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            let b2 := std.threads.launch(invocation sendValue(take d1, 5))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            let b3 := std.threads.launch(invocation sendValue(take d2, 6))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            mpsc.closeReceiver(take rxb)
            println(std.threads.join(take b1))
            println(std.threads.join(take b2))
            println(std.threads.join(take b3))
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "0\n1\n2\n3\n0\n0\n0\nclosed\n4\n5\n6\n"
        )
    }

    func testMpscSplitFourWorkersClosesAfterJoin() async throws {
        let source = channelsImports + """
        fn worker(take tx: single mut ptr MpscSender<Int>, value: Int) -> Int {
            let _ := tx.send(value)
            return value
        }
        fn main() {
            let (tx, rx) := mpsc.bounded<Int>(4)
            var senders := mpsc.split(take tx, 4)
            let s0 := senders.remove(0)
            let s1 := senders.remove(0)
            let s2 := senders.remove(0)
            let s3 := senders.remove(0)
            let h0 := std.threads.launch(invocation worker(take s0, 1))
            let h1 := std.threads.launch(invocation worker(take s1, 2))
            let h2 := std.threads.launch(invocation worker(take s2, 3))
            let h3 := std.threads.launch(invocation worker(take s3, 4))
            var total := 0
            for _ in 0..<4 {
                match rx.recv() {
                    RecvResult.Value(v) => { total := total + v }
                    RecvResult.Closed => { println("bad-early") }
                }
            }
            println(total)
            let r0 := std.threads.join(take h0)
            let r1 := std.threads.join(take h1)
            let r2 := std.threads.join(take h2)
            let r3 := std.threads.join(take h3)
            println(r0 + r1 + r2 + r3)
            match rx.recv() {
                RecvResult.Closed => { println("closed") }
                RecvResult.Value(v) => { println(v) }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "10\n10\nclosed\n")
    }

    func testReleaseBuildCancelsParkedSelfSendViaSiblingFailure() async throws {
        let source = channelsImports + """
        fn pair(take tx: single mut ptr Sender<Int>, take rx: single mut ptr Receiver<Int>) -> Int {
            if rx.isClosed() { return 0 }
            let _ := tx.send(1)
            return 0
        }
        fn failWorker() -> Int {
            panic("release-cancel")
            return 0
        }
        fn main() {
            let (tx, rx) := channel.rendezvous<Int>()
            let h1 := std.threads.launch(invocation pair(take tx, take rx))
            std.time.sleep(std.time.durationFromMilliseconds(30))
            let h2 := std.threads.launch(invocation failWorker())
            std.threads.join(take h2)
            std.threads.join(take h1)
        }
        """
        await assertThrowsAsync(try await run(source, buildMode: .release)) { error in
            guard let typedErr = error as? LilaRuntimeError,
                  case .threadError(_, let message) = typedErr.kind else {
                XCTFail("Expected threadError, got \(error)")
                return
            }
            XCTAssertTrue(message.contains("release-cancel"))
        }
    }

    func testMpscRequestReplyWithOneShotReceiverClosedOnInvalidKey() async throws {
        let source = channelsImports + """
        union CacheCmd =
            | Get(key: String, reply: single mut ptr OneShotSender<Optional<Int>>)
            | Quit
        union StopSignal = | Done

        fn worker(take rx: single mut ptr MpscReceiver<CacheCmd>, take quitTx: single mut ptr OneShotSender<StopSignal>) -> Int {
            while true {
                match rx.recv() {
                    RecvResult.Value(CacheCmd.Get(key, reply)) => {
                        if key == "valid" {
                            let _ := oneshot.send(take reply, Some(41))
                        }
                    }
                    RecvResult.Value(CacheCmd.Quit) => {
                        let _ := oneshot.send(take quitTx, StopSignal.Done)
                        return 0
                    }
                    RecvResult.Closed => { return 0 }
                }
            }
            return 0
        }

        fn main() {
            let (tx, rx) := mpsc.bounded<CacheCmd>(4)
            let (quitTx, quitRx) := oneshot.create<StopSignal>()
            let h := std.threads.launch(invocation worker(take rx, take quitTx))
            let (replyTx1, replyRx1) := oneshot.create<Optional<Int>>()
            let _ := tx.send(CacheCmd.Get(key: "valid", reply: take replyTx1))
            match oneshot.recv(take replyRx1) {
                RecvResult.Value(opt) => {
                    match opt {
                        Some(v) => { println(v) }
                        None => { println("none") }
                    }
                }
                RecvResult.Closed => { println("closed-valid") }
            }
            let (replyTx2, replyRx2) := oneshot.create<Optional<Int>>()
            let _ := tx.send(CacheCmd.Get(key: "invalid", reply: take replyTx2))
            match oneshot.recv(take replyRx2) {
                RecvResult.Value(_) => { println("bad-value") }
                RecvResult.Closed => { println("closed-invalid") }
            }
            let _ := tx.send(CacheCmd.Quit)
            match oneshot.recv(take quitRx) {
                RecvResult.Value(_) => { println("quit") }
                RecvResult.Closed => { println("bad-quit") }
            }
            std.threads.join(take h)
        }
        """
        try await assertEqualAsync(try await run(source), "41\nclosed-invalid\nquit\n")
    }
}
