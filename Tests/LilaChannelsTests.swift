import XCTest
@testable import LilaCompiler

final class LilaChannelsTests: LilaTestCase {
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
        oneshot, channel, mpsc, mpmc,
        SendResult, TrySendResult, RecvResult, TryRecvResult,
        OneShotSender, OneShotReceiver,
        Sender, Receiver,
        MpscSender, MpscReceiver,
        MpmcSender, MpmcReceiver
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
        isolated object Iso { var v: Int := 0 }
        @sideEffects(Pure) fn addOne(x: Int) -> Int = x + 1
        fn main() {
            let (a, b) := channel.bounded<Int>(4)
            let (c, d) := channel.bounded<single mut ptr Job>(4)
            let (e, f) := channel.bounded<multiple const ptr Config>(4)
            let (g, h) := channel.bounded<sync mut ptr Counter>(4)
            let (k, l) := channel.bounded<(Int, String)>(4)
            let (m, n) := channel.bounded<Iso>(4)
            println("ok")
        }
        """
        try await assertEqualAsync(try await run(permitted), "ok\n")

        let rejectedSources: [String] = [
            channelsImports + "fn main() { let _ := channel.bounded<view Int>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<local Slice<Int>>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<single const ptr Invocation<Int>>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<single const ptr LiThreadHandle<Int>>(4) }",
            channelsImports + "fn main() { let _ := channel.bounded<@sideEffects(Pure) (Int) -> Int>(4) }",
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
            var g: Int := 0
            struct Bad { deinit { g := 1 } }
            isolated object BadIso { var inner: Bad := Bad() }
            open std.channels { channel }
            fn main() { let _ := channel.bounded<BadIso>(4) }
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

    // MARK: - MPMC Channels (`std.channels.mpmc`)

    func testMpmcFanOutFanInAndExactOnceDelivery() async throws {
        let source = channelsImports + """
        fn producer(take tx: single mut ptr MpmcSender<Int>, start: Int, count: Int) -> Int {
            var i := 0
            while i < count {
                match tx.send(start + i) {
                    SendResult.Sent => {}
                    SendResult.Disconnected(_) => { return -1 }
                }
                i := i + 1
            }
            return count
        }

        fn consumer(take rx: single mut ptr MpmcReceiver<Int>) -> Int {
            var sum := 0
            while true {
                match rx.recv() {
                    RecvResult.Value(v) => { sum := sum + v }
                    RecvResult.Closed => { return sum }
                }
            }
            return sum
        }

        fn main() {
            let (tx, rx) := mpmc.bounded<Int>(4)
            var txs := mpmc.splitSender(take tx, 3)
            var rxs := mpmc.splitReceiver(take rx, 4)

            let t0 := txs.remove(0)
            let t1 := txs.remove(0)
            let t2 := txs.remove(0)
            let p0 := std.threads.launch(invocation producer(take t0, 1, 10))
            let p1 := std.threads.launch(invocation producer(take t1, 11, 10))
            let p2 := std.threads.launch(invocation producer(take t2, 21, 10))

            let r0 := rxs.remove(0)
            let r1 := rxs.remove(0)
            let r2 := rxs.remove(0)
            let r3 := rxs.remove(0)
            let c0 := std.threads.launch(invocation consumer(take r0))
            let c1 := std.threads.launch(invocation consumer(take r1))
            let c2 := std.threads.launch(invocation consumer(take r2))
            let c3 := std.threads.launch(invocation consumer(take r3))

            let sent := std.threads.join(take p0) + std.threads.join(take p1) + std.threads.join(take p2)
            let total := std.threads.join(take c0) + std.threads.join(take c1) + std.threads.join(take c2) + std.threads.join(take c3)
            println(sent)
            println(total)
        }
        """
        // sum(1..30) = 465
        try await assertEqualAsync(try await run(source), "30\n465\n")
    }

    func testMpmcPartialReceiverDropAndIsClosedDrainSemantics() async throws {
        let source = channelsImports + """
        fn main() {
            let (tx, rx1) := mpmc.bounded<Int>(4)
            let rx2 := rx1.clone()
            let _ := tx.trySend(10)
            let _ := tx.trySend(20)
            let _ := tx.trySend(30)

            // Dropping 1 of 2 receivers keeps the channel open and buffered items intact.
            mpmc.closeReceiver(take rx1)
            println(tx.isClosed())

            // Closing the last sender leaves rx2.isClosed() == false until all buffered items drain.
            mpmc.closeSender(take tx)
            println(rx2.isClosed())

            var i := 0
            while i < 3 {
                match rx2.recv() {
                    RecvResult.Value(v) => { println(v) }
                    RecvResult.Closed => { println("bad-closed") }
                }
                i := i + 1
            }
            println(rx2.isClosed())
            match rx2.tryRecv() {
                TryRecvResult.Closed => { println("drained-closed") }
                _ => { println("bad-after-drain") }
            }
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "false\nfalse\n10\n20\n30\ntrue\ndrained-closed\n"
        )
    }

    func testMpmcLastReceiverDropFifoDeinitAndBlockedSenderWake() async throws {
        let source = channelsImports + """
        struct WorkItem {
            id: Int
            deinit { println(self.id) }
        }

        fn blockedSender(take tx: single mut ptr MpmcSender<single mut ptr WorkItem>) -> Int {
            let extra: single mut ptr WorkItem := WorkItem(id: 99)
            match tx.send(take extra) {
                SendResult.Sent => { return -1 }
                SendResult.Disconnected(item) => { return item.id }
            }
        }

        fn main() {
            let (tx, rx1) := mpmc.bounded<single mut ptr WorkItem>(3)
            let rx2 := rx1.clone()
            let a: single mut ptr WorkItem := WorkItem(id: 1)
            let b: single mut ptr WorkItem := WorkItem(id: 2)
            let c: single mut ptr WorkItem := WorkItem(id: 3)
            let _ := tx.trySend(take a)
            let _ := tx.trySend(take b)
            let _ := tx.trySend(take c)

            let senderThread := std.threads.launch(invocation blockedSender(take tx))
            std.time.sleep(std.time.durationFromMilliseconds(20))

            println("--drop-first--")
            mpmc.closeReceiver(take rx1)
            println("--drop-last--")
            mpmc.closeReceiver(take rx2)
            let returned := std.threads.join(take senderThread)
            println("--joined--")
            println(returned)
        }
        """
        let output = try await run(source)
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertEqual(Array(lines.prefix(2)), ["--drop-first--", "--drop-last--"])
        guard lines.count == 8, lines[6] == "--joined--", lines[7] == "99" else {
            return XCTFail("unexpected output: \(output)")
        }
        let beforeJoin = Array(lines[2..<6])
        XCTAssertEqual(beforeJoin.sorted(), ["1", "2", "3", "99"])
        XCTAssertEqual(beforeJoin.filter { $0 != "99" }, ["1", "2", "3"])
    }

    func testMpmcDropOutsideLockSelfReferentialSenderReentrancy() async throws {
        let source = channelsImports + """
        struct Holder {
            id: Int
            tx: single mut ptr MpmcSender<single mut ptr Holder>
            deinit {
                println(self.id)
            }
        }

        struct Plain {
            id: Int
            deinit {
                println(self.id)
            }
        }

        fn main() {
            // Case (a): shouldFreeCore == false (nested MpmcSender drops the core itself outside lock).
            {
                let (tx, rx) := mpmc.bounded<single mut ptr Holder>(2)
                let nested := tx.clone()
                let h: single mut ptr Holder := Holder(id: 42, tx: take nested)
                let _ := tx.trySend(take h)
                mpmc.closeSender(take tx)
                println("before-last-rx")
                mpmc.closeReceiver(take rx)
                println("after-last-rx")
            }
            // Case (b): shouldFreeCore == true (normal last-receiver drop with unread items).
            {
                let (tx, rx) := mpmc.bounded<single mut ptr Plain>(2)
                let p1: single mut ptr Plain := Plain(id: 7)
                let p2: single mut ptr Plain := Plain(id: 8)
                let _ := tx.trySend(take p1)
                let _ := tx.trySend(take p2)
                mpmc.closeSender(take tx)
                mpmc.closeReceiver(take rx)
                println("after-plain-rx")
            }
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "before-last-rx\n42\nafter-last-rx\n7\n8\nafter-plain-rx\n"
        )
    }

    func testMpmcRendezvousStressAndCompletedPrecedence() async throws {
        let source = channelsImports + """
        struct Job {
            id: Int
            deinit {
                if self.id < 0 {
                    println("bad-neg")
                }
            }
        }

        fn rSender(take tx: single mut ptr MpmcSender<single mut ptr Job>, base: Int, count: Int) -> Int {
            var delivered := 0
            var i := 0
            while i < count {
                let job: single mut ptr Job := Job(id: base + i)
                match tx.send(take job) {
                    SendResult.Sent => { delivered := delivered + 1 }
                    SendResult.Disconnected(j) => { let _ := j.id }
                }
                i := i + 1
            }
            return delivered
        }

        fn rTrySender(take tx: single mut ptr MpmcSender<single mut ptr Job>, base: Int) -> Int {
            let job: single mut ptr Job := Job(id: base)
            match tx.trySend(take job) {
                TrySendResult.Sent => { return 1 }
                TrySendResult.Full(j) => {
                    let _ := j.id
                    return 0
                }
                TrySendResult.Disconnected(j) => {
                    let _ := j.id
                    return 0
                }
            }
        }

        fn rReceiver(take rx: single mut ptr MpmcReceiver<single mut ptr Job>) -> Int {
            var got := 0
            while true {
                match rx.recv() {
                    RecvResult.Value(j) => {
                        let _ := j.id
                        got := got + 1
                    }
                    RecvResult.Closed => { return got }
                }
            }
            return got
        }

        fn rRecvOnceAndDrop(take rx: single mut ptr MpmcReceiver<single mut ptr Job>) -> Int {
            match rx.recv() {
                RecvResult.Value(j) => { return j.id }
                RecvResult.Closed => { return -1 }
            }
        }

        fn main() {
            // Stress: 3 senders + 3 receivers + concurrent trySend/tryRecv.
            let (tx, rx) := mpmc.rendezvous<single mut ptr Job>()
            let tryTx := tx.clone()
            let tryRx := rx.clone()
            var txs := mpmc.splitSender(take tx, 3)
            var rxs := mpmc.splitReceiver(take rx, 3)
            let s0 := txs.remove(0)
            let s1 := txs.remove(0)
            let s2 := txs.remove(0)
            let rc0 := rxs.remove(0)
            let rc1 := rxs.remove(0)
            let rc2 := rxs.remove(0)

            let hS0 := std.threads.launch(invocation rSender(take s0, 1, 5))
            let hS1 := std.threads.launch(invocation rSender(take s1, 10, 5))
            let hS2 := std.threads.launch(invocation rSender(take s2, 20, 5))
            let hR0 := std.threads.launch(invocation rReceiver(take rc0))
            let hR1 := std.threads.launch(invocation rReceiver(take rc1))
            let hR2 := std.threads.launch(invocation rReceiver(take rc2))
            let extraSent := rTrySender(take tryTx, 99)
            var extraRecv := 0
            match tryRx.tryRecv() {
                TryRecvResult.Value(j) => {
                    let _ := j.id
                    extraRecv := 1
                }
                TryRecvResult.Empty => {}
                TryRecvResult.Closed => {}
            }
            mpmc.closeReceiver(take tryRx)
            let totalSent := std.threads.join(take hS0) + std.threads.join(take hS1) + std.threads.join(take hS2) + extraSent
            let totalRecv := std.threads.join(take hR0) + std.threads.join(take hR1) + std.threads.join(take hR2) + extraRecv
            println(totalSent == totalRecv)

            // Completed precedence: receiver claims value and drops immediately.
            let (ptx, prx) := mpmc.rendezvous<single mut ptr Job>()
            let hRx := std.threads.launch(invocation rRecvOnceAndDrop(take prx))
            let job: single mut ptr Job := Job(id: 77)
            match ptx.send(take job) {
                SendResult.Sent => { println("sent-ok") }
                SendResult.Disconnected(_) => { println("bad-disconnected") }
            }
            println(std.threads.join(take hRx))
        }
        """
        try await assertEqualAsync(try await run(source), "true\nsent-ok\n77\n")
    }

    func testMpmcRendezvousCloseWithParkedPeers() async throws {
        let source = channelsImports + """
        fn parkedSend(take tx: single mut ptr MpmcSender<Int>, val: Int) -> Int {
            match tx.send(val) {
                SendResult.Sent => { return -1 }
                SendResult.Disconnected(v) => { return v }
            }
        }

        fn parkedRecv(take rx: single mut ptr MpmcReceiver<Int>) -> Int {
            match rx.recv() {
                RecvResult.Value(v) => { return v }
                RecvResult.Closed => { return 1 }
            }
        }

        fn main() {
            // (a) 2 senders parked, drop last receiver.
            let (stx, srx) := mpmc.rendezvous<Int>()
            let stx2 := stx.clone()
            let hs1 := std.threads.launch(invocation parkedSend(take stx, 11))
            let hs2 := std.threads.launch(invocation parkedSend(take stx2, 22))
            std.time.sleep(std.time.durationFromMilliseconds(20))
            mpmc.closeReceiver(take srx)
            println(std.threads.join(take hs1) + std.threads.join(take hs2))

            // (b) 2 receivers parked, drop last sender.
            let (rtx, rrx) := mpmc.rendezvous<Int>()
            let rrx2 := rrx.clone()
            let hr1 := std.threads.launch(invocation parkedRecv(take rrx))
            let hr2 := std.threads.launch(invocation parkedRecv(take rrx2))
            std.time.sleep(std.time.durationFromMilliseconds(20))
            mpmc.closeSender(take rtx)
            println(std.threads.join(take hr1) + std.threads.join(take hr2))
        }
        """
        try await assertEqualAsync(try await run(source), "33\n2\n")
    }

    func testMpmcBoundedZeroAndSplitEdgeCasesAndTraps() async throws {
        let source = channelsImports + """
        fn handoffSender(take tx: single mut ptr MpmcSender<Int>) -> Int {
            match tx.send(55) {
                SendResult.Sent => { return 1 }
                SendResult.Disconnected(_) => { return 0 }
            }
        }

        fn main() {
            // bounded(0) behaves identically to rendezvous().
            let (tx0, rx0) := mpmc.bounded<Int>(0)
            match tx0.trySend(5) {
                TrySendResult.Full(v) => { println(v) }
                _ => { println("bad-full") }
            }
            match rx0.tryRecv() {
                TryRecvResult.Empty => { println("empty") }
                _ => { println("bad-empty") }
            }
            let h := std.threads.launch(invocation handoffSender(take tx0))
            match rx0.recv() {
                RecvResult.Value(v) => { println(v) }
                RecvResult.Closed => { println("bad-closed") }
            }
            println(std.threads.join(take h))

            // splitSender(1) / splitReceiver(1) keep channel open.
            let (tx1, rx1) := mpmc.bounded<Int>(2)
            var s1 := mpmc.splitSender(take tx1, 1)
            var r1 := mpmc.splitReceiver(take rx1, 1)
            let s := s1.remove(0)
            let r := r1.remove(0)
            let _ := s.trySend(9)
            match r.tryRecv() {
                TryRecvResult.Value(v) => { println(v) }
                _ => { println("bad-split1") }
            }

            // splitSender(0) / splitReceiver(0) return [] and close their side.
            let es := mpmc.splitSender(take s, 0)
            println(es.count())
            println(r.isClosed())
            let er := mpmc.splitReceiver(take r, 0)
            println(er.count())
        }
        """
        try await assertEqualAsync(try await run(source), "5\nempty\n55\n1\n9\n0\ntrue\n0\n")

        await assertRuntimeTrap(channelsImports + "fn main() { let _ := mpmc.bounded<Int>(-1) }")
        await assertRuntimeTrap(channelsImports + """
        fn main() {
            let (tx, rx) := mpmc.bounded<Int>(2)
            let _ := mpmc.splitSender(take tx, -1)
            mpmc.closeReceiver(take rx)
        }
        """)
        await assertRuntimeTrap(channelsImports + """
        fn main() {
            let (tx, rx) := mpmc.bounded<Int>(2)
            let _ := mpmc.splitReceiver(take rx, -1)
            mpmc.closeSender(take tx)
        }
        """)
    }

    func testMpmcFreezeViewCloneAndPureReadRejection() async throws {
        let source = channelsImports + """
        fn freezeAndViewTx(take tx: single mut ptr MpmcSender<Int>) -> single mut ptr MpmcSender<Int> {
            let ftx: single const ptr MpmcSender<Int> := take tx
            let _ := ftx.isClosed()
            let c1 := ftx.clone()
            let v: view MpmcSender<Int> := c1
            let c2 := v.clone()
            let vp: view (single const ptr MpmcSender<Int>) := ftx
            let c3 := vp.clone()
            // `c2` and `c3` are independent `single mut ptr` handles with no `@lifetime(self)` lock.
            let _ := c2.isClosed()
            mpmc.closeSender(take c3)
            return take c2
        }

        fn freezeAndViewRx(take rx: single mut ptr MpmcReceiver<Int>) -> single mut ptr MpmcReceiver<Int> {
            let frx: single const ptr MpmcReceiver<Int> := take rx
            let _ := frx.isClosed()
            let c1 := frx.clone()
            let v: view MpmcReceiver<Int> := c1
            let c2 := v.clone()
            let vp: view (single const ptr MpmcReceiver<Int>) := frx
            let c3 := vp.clone()
            let _ := c2.isClosed()
            mpmc.closeReceiver(take c3)
            return take c2
        }

        fn main() {
            let (tx, rx) := mpmc.bounded<Int>(2)
            let tx2 := freezeAndViewTx(take tx)
            let rx2 := freezeAndViewRx(take rx)
            let _ := tx2.trySend(123)
            match rx2.tryRecv() {
                TryRecvResult.Value(v) => { println(v) }
                _ => { println("bad") }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "123\n")

        let pureReadCases = [
            """
            fn main() {
                let (tx, rx) := mpmc.bounded<Int>(2)
                if true and tx.clone().isClosed() { println("x") }
                mpmc.closeReceiver(take rx)
            }
            """,
            """
            fn main() {
                let (tx, rx) := mpmc.bounded<Int>(2)
                if rx.clone().isClosed() { println("x") }
                mpmc.closeSender(take tx)
            }
            """,
            """
            fn main() {
                let (tx, rx) := mpsc.bounded<Int>(2)
                if tx.clone().isClosed() { println("x") }
                mpsc.closeReceiver(take rx)
            }
            """,
        ]
        for bad in pureReadCases {
            await assertCompileError(channelsImports + bad) { error in
                if case .pureReadConditionViolation = error.kind { return true }
                return false
            }
        }
    }

    func testMpmcReceiverDeinitEffectPropagationAndShallowReflect() async throws {
        let okSource = channelsImports + """
        struct Wrap {
            tx: single mut ptr MpmcSender<Int>
        }

        comptime {
            let effs := reflect.deinitSideEffects(MpmcReceiver<single mut ptr MpmcSender<Int>>)
            if effs.count() != 1 or effs.get(0) != ReflectSideEffect.ChannelsRecv {
                compileError("expected shallow reflect.deinitSideEffects == [ChannelsRecv]")
            }
        }

        @sideEffects(Channels)
        fn dropWrapped(take rx: single mut ptr MpmcReceiver<Wrap>) {}

        @sideEffects(Channels)
        fn closeWrapped(take rx: single mut ptr MpmcReceiver<Wrap>) {
            mpmc.closeReceiver(take rx)
        }

        @sideEffects(Channels)
        fn splitWrapped(take rx: single mut ptr MpmcReceiver<Wrap>) -> Array<single mut ptr MpmcReceiver<Wrap>> {
            return mpmc.splitReceiver(take rx, 2)
        }

        @sideEffects(Channels.Recv)
        fn dropPlainInt(take rx: single mut ptr MpmcReceiver<Int>) {}

        fn main() {
            let (tx, rx) := mpmc.bounded<Wrap>(2)
            let (itx, irx) := mpmc.bounded<Int>(2)
            dropWrapped(take rx)
            mpmc.closeSender(take tx)
            dropPlainInt(take irx)
            mpmc.closeSender(take itx)

            let (tx2, rx2) := mpmc.bounded<Wrap>(2)
            closeWrapped(take rx2)
            mpmc.closeSender(take tx2)

            let (tx3, rx3) := mpmc.bounded<Wrap>(2)
            let _ := splitWrapped(take rx3)
            mpmc.closeSender(take tx3)

            // Recursive type cycle-breaking check.
            let (tx4, rx4) := mpmc.bounded<single mut ptr MpmcSender<Int>>(1)
            let (stx, srx) := mpmc.bounded<Int>(1)
            let _ := tx4.trySend(take stx)
            mpmc.closeReceiver(take rx4)
            mpmc.closeSender(take tx4)
            mpmc.closeReceiver(take srx)
            println("ok")
        }
        """
        try await assertEqualAsync(try await run(okSource), "ok\n")

        let badDrop = channelsImports + """
        @sideEffects(Channels.Recv)
        fn bad(take rx: single mut ptr MpmcReceiver<single mut ptr MpmcSender<Int>>) {}
        fn main() {}
        """
        await assertCompileError(badDrop) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        let badWrapClose = channelsImports + """
        struct Wrap { tx: single mut ptr MpmcSender<Int> }
        @sideEffects(Channels.Recv)
        fn bad(take rx: single mut ptr MpmcReceiver<Wrap>) {
            mpmc.closeReceiver(take rx)
        }
        fn main() {}
        """
        await assertCompileError(badWrapClose) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        let badWrapSplit = channelsImports + """
        struct Wrap { tx: single mut ptr MpmcSender<Int> }
        @sideEffects(Channels.Recv)
        fn bad(take rx: single mut ptr MpmcReceiver<Wrap>) -> Array<single mut ptr MpmcReceiver<Wrap>> {
            return mpmc.splitReceiver(take rx, 2)
        }
        fn main() {}
        """
        await assertCompileError(badWrapSplit) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        // Recursive type must terminate cleanly without stack overflow.
        let recursiveOk = channelsImports + """
        object SelfRx {
            public let rx: Optional<single mut ptr MpmcReceiver<single mut ptr SelfRx>>
            public fn init(take rx: Optional<single mut ptr MpmcReceiver<single mut ptr SelfRx>>) {
                self.rx := take rx
            }
        }
        @sideEffects(Channels.Recv)
        fn touch(take s: single mut ptr SelfRx) {}
        fn main() {
            let s: single mut ptr SelfRx := SelfRx(rx: None)
            touch(take s)
            println("recursive-ok")
        }
        """
        try await assertEqualAsync(try await run(recursiveOk), "recursive-ok\n")
    }

    func testMpmcMonitorOptInAndTransferability() async throws {
        let okMonitor = channelsImports + """
        @sideEffects(Channels.Recv)
        synchronized object Poller {
            @sideEffects(Channels.Recv)
            public mutating fn poll(rx: mut MpmcReceiver<Int>) -> Int {
                match rx.tryRecv() {
                    TryRecvResult.Value(v) => { return v }
                    TryRecvResult.Empty => { return 0 }
                    TryRecvResult.Closed => { return -1 }
                }
            }
        }
        fn main() {
            let (tx, rx) := mpmc.bounded<Int>(2)
            let p: sync mut ptr Poller := Poller()
            let _ := tx.trySend(14)
            println(p.poll(mut rx))
            mpmc.closeSender(take tx)
            mpmc.closeReceiver(take rx)
        }
        """
        try await assertEqualAsync(try await run(okMonitor), "14\n")

        let badMonitorBlocking = channelsImports + """
        @sideEffects(Channels.Recv)
        synchronized object Poller {
            @sideEffects(Channels.Recv)
            public mutating fn wait(rx: mut MpmcReceiver<Int>) -> Int {
                match rx.recv() {
                    RecvResult.Value(v) => { return v }
                    RecvResult.Closed => { return -1 }
                }
            }
        }
        fn main() {}
        """
        await assertCompileError(badMonitorBlocking) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        let badMonitorEffectfulDeinit = channelsImports + """
        struct BlockingDrop {
            id: Int
            deinit {
                std.time.sleep(std.time.durationFromMilliseconds(1))
            }
        }
        @sideEffects(Channels.Recv)
        synchronized object Poller {
            @sideEffects(Channels.Recv)
            public mutating fn dropIt(take rx: single mut ptr MpmcReceiver<BlockingDrop>) {}
        }
        fn main() {}
        """
        await assertCompileError(badMonitorEffectfulDeinit) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        let badViewElement = channelsImports + """
        fn main() {
            let _ := mpmc.bounded<view Int>(4)
        }
        """
        await assertCompileError(badViewElement) { error in
            if case .pointerError = error.kind { return true }
            return false
        }
    }

    func testMpmcZeroSizedStructAndDeinit() async throws {
        let source = channelsImports + """
        struct Signal {}
        struct DropSignal {
            deinit { println("zst-drop") }
        }

        fn sendZst(take tx: single mut ptr MpmcSender<Signal>) -> Int {
            match tx.send(Signal()) {
                SendResult.Sent => { return 1 }
                SendResult.Disconnected(_) => { return 0 }
            }
        }

        fn main() {
            // Bounded ZST
            let (tx, rx) := mpmc.bounded<Signal>(4)
            let _ := tx.trySend(Signal())
            match rx.tryRecv() {
                TryRecvResult.Value(_) => { println("bounded-zst") }
                _ => { println("bad-bounded-zst") }
            }
            mpmc.closeSender(take tx)
            mpmc.closeReceiver(take rx)

            // Rendezvous ZST
            let (rtx, rrx) := mpmc.rendezvous<Signal>()
            let h := std.threads.launch(invocation sendZst(take rtx))
            match rrx.recv() {
                RecvResult.Value(_) => { println("rendezvous-zst") }
                RecvResult.Closed => { println("bad-rendezvous-zst") }
            }
            println(std.threads.join(take h))

            // ZST with deinit dropped unread on last-receiver close
            let (dtx, drx) := mpmc.bounded<DropSignal>(4)
            let _ := dtx.trySend(DropSignal())
            let _ := dtx.trySend(DropSignal())
            mpmc.closeSender(take dtx)
            mpmc.closeReceiver(take drx)
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "bounded-zst\nrendezvous-zst\n1\nzst-drop\nzst-drop\n"
        )
    }

    func testAllChannelReceiversPropagateTransitiveDeinitEffects() async throws {
        let okSource = channelsImports + """
        struct Wrap {
            tx: single mut ptr Sender<Int>
        }

        comptime {
            let os := reflect.deinitSideEffects(OneShotReceiver<Wrap>)
            let ch := reflect.deinitSideEffects(Receiver<Wrap>)
            let mp := reflect.deinitSideEffects(MpscReceiver<Wrap>)
            if os.count() != 1 or os.get(0) != ReflectSideEffect.ChannelsRecv {
                compileError("expected shallow reflect.deinitSideEffects(OneShotReceiver) == [ChannelsRecv]")
            }
            if ch.count() != 1 or ch.get(0) != ReflectSideEffect.ChannelsRecv {
                compileError("expected shallow reflect.deinitSideEffects(Receiver) == [ChannelsRecv]")
            }
            if mp.count() != 1 or mp.get(0) != ReflectSideEffect.ChannelsRecv {
                compileError("expected shallow reflect.deinitSideEffects(MpscReceiver) == [ChannelsRecv]")
            }
        }

        @sideEffects(Channels)
        fn dropAll(
            take osRx: single mut ptr OneShotReceiver<Wrap>,
            take chRx: single mut ptr Receiver<Wrap>,
            take mpRx: single mut ptr MpscReceiver<Wrap>
        ) {}

        @sideEffects(Channels)
        fn closeAll(
            take chRx: single mut ptr Receiver<Wrap>,
            take mpRx: single mut ptr MpscReceiver<Wrap>
        ) {
            channel.closeReceiver(take chRx)
            mpsc.closeReceiver(take mpRx)
        }

        // `oneshot.recv` moves the single payload out before `rx` exits scope, so callers
        // that forward the result need only `Channels.Recv, Blocking`.
        @sideEffects(Channels.Recv, Blocking)
        fn forwardOneShot(take rx: single mut ptr OneShotReceiver<Wrap>) -> RecvResult<Wrap> {
            return oneshot.recv(take rx)
        }

        fn main() {
            let (otx, orx) := oneshot.create<Wrap>()
            let (ctx, crx) := channel.bounded<Wrap>(2)
            let (mtx, mrx) := mpsc.bounded<Wrap>(2)
            dropAll(take orx, take crx, take mrx)
            channel.closeSender(take ctx)
            mpsc.closeSender(take mtx)

            let (ctx2, crx2) := channel.bounded<Wrap>(2)
            let (mtx2, mrx2) := mpsc.bounded<Wrap>(2)
            closeAll(take crx2, take mrx2)
            channel.closeSender(take ctx2)
            mpsc.closeSender(take mtx2)

            let (otx2, orx2) := oneshot.create<Wrap>()
            let (innerTx, innerRx) := channel.bounded<Int>(1)
            let _ := oneshot.send(take otx2, Wrap(tx: take innerTx))
            match forwardOneShot(take orx2) {
                RecvResult.Value(_) => { println("forwarded") }
                RecvResult.Closed => { println("bad-closed") }
            }
            channel.closeReceiver(take innerRx)
            println("parity-ok")
        }
        """
        try await assertEqualAsync(try await run(okSource), "forwarded\nparity-ok\n")

        let negativeCases = [
            """
            struct Wrap { tx: single mut ptr Sender<Int> }
            @sideEffects(Channels.Recv)
            fn bad(take rx: single mut ptr Receiver<Wrap>) {}
            fn main() {}
            """,
            """
            struct Wrap { tx: single mut ptr Sender<Int> }
            @sideEffects(Channels.Recv)
            fn bad(take rx: single mut ptr Receiver<Wrap>) {
                channel.closeReceiver(take rx)
            }
            fn main() {}
            """,
            """
            struct Wrap { tx: single mut ptr Sender<Int> }
            @sideEffects(Channels.Recv)
            fn bad(take rx: single mut ptr MpscReceiver<Wrap>) {}
            fn main() {}
            """,
            """
            struct Wrap { tx: single mut ptr Sender<Int> }
            @sideEffects(Channels.Recv)
            fn bad(take rx: single mut ptr MpscReceiver<Wrap>) {
                mpsc.closeReceiver(take rx)
            }
            fn main() {}
            """,
            """
            struct Wrap { tx: single mut ptr Sender<Int> }
            @sideEffects(Channels.Recv)
            fn bad(take rx: single mut ptr OneShotReceiver<Wrap>) {}
            fn main() {}
            """,
        ]
        for bad in negativeCases {
            await assertCompileError(channelsImports + bad) { error in
                if case .sideEffectNotPermitted = error.kind { return true }
                return false
            }
        }
    }
}
