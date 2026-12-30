import XCTest
@testable import LilaCompiler

final class TakeAndControlFlowTests: LilaTestCase {
    // MARK: - 1. `take` × `where` helpers

    func testRUN_takeWithWhereHelpersFreezeShareAndOptionalFreeze() async throws {
        let source = """
        open std.convert { intToString }
        struct Plain { v: Int }
        struct Data {
            v: Int
            deinit { println("drop:" ++ intToString(self.v)) }
        }

        fn process(take p: single mut ptr Data) -> Int {
            return freezeAndRead(take p)
        } where {
            fn freezeAndRead(take q: single const ptr Data) -> Int {
                return q.v + 1
            }
        }

        fn main() {
            let d: single mut ptr Data := Data(v: 10)
            println(process(take d))

            let i: single mut ptr Plain := Plain(v: 41)
            let shared: multiple const ptr Plain := take i
            println(shared.v + 1)

            var slot: Optional<single mut ptr Plain> := Some(Plain(v: 7))
            match take slot {
                Some(p) => {
                    let fp: single const ptr Plain := take p
                    println(fp.v)
                }
                None => { println(0) }
            }
            match slot {
                Some(_) => { println("bad") }
                None => { println("none") }
            }
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "drop:10\n11\n42\n7\nnone\n")
    }

    func testNEG_takeWithWhereHelpersAndPinnedNonCopyable() {
        // Use-after-move after passing take p to where helper
        SoundnessTestSupport.assertCompileError("""
        struct Box { v: Int }
        fn f(take p: single mut ptr Box) -> Int {
            let x := eat(take p)
            return x + p.v
        } where {
            fn eat(take q: single mut ptr Box) -> Int = q.v
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("moved"), msg)
        }

        // `take` on pinned non-copyable local (deinit struct)
        SoundnessTestSupport.assertCompileError("""
        struct Res { id: Int, deinit {} }
        fn eat(r: Res) {}
        fn main() {
            let r := Res(id: 1)
            eat(take r)
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Capturing outer local inside `where`
        SoundnessTestSupport.assertCompileError("""
        fn f(x: Int) -> Int {
            return helper()
        } where {
            fn helper() -> Int = x
        }
        fn main() {}
        """) { err in
            switch err.kind {
            case .cannotCaptureLocalVariable, .undefinedVariable:
                break
            default:
                XCTFail("Expected cannotCaptureLocalVariable or undefinedVariable, got \(err)")
            }
        }

        // `where` free function in `isolated object` taking `link T`
        SoundnessTestSupport.assertCompileError("""
        isolated object Box {
            var head: Optional<link Node>
            public fn init() { self.head := None }
            isolated fn bad(n: link Node) -> Int = helper(n)
        } where {
            struct Node { v: Int }
            fn helper(n: link Node) -> Int = n.v
        }
        fn main() {}
        """) { err in
            switch err.kind {
            case .isolationError, .pointerError:
                break
            default:
                XCTFail("Expected isolationError or pointerError, got \(err)")
            }
        }
    }

    // MARK: - 2. `take` × Closures (all 3 tiers)

    func testRUN_closureTakeAndDestructiveOptAndBareOwnedDrop() async throws {
        let source = """
        struct Data {
            v: Int
        }

        fn main() {
            let p: single mut ptr Data := Data(v: 5)
            let owned: single const ptr @effects(Pure) () -> Int := @effects(Pure) fn [take p] () -> Int {
                return p.v * 2
            }
            println(owned())

            var opt: Optional<single mut ptr Data> := Some(Data(v: 9))
            let readOpt := fn [take opt] () -> Int {
                match opt {
                    Some(v) => { return v.v }
                    None => { return -1 }
                }
            }
            println(readOpt())
            match opt {
                Some(_) => { println("bad") }
                None => { println("empty") }
            }

            // Bare owned closure expression statement must drop captured `single ptr`
            let p2: single mut ptr Data := Data(v: 99)
            let _ := fn [take p2] () -> Int { return p2.v }

            struct Cfg { v: Int }
            let cfg := Cfg(v: 101)
            let scale := fn [v := cfg.v] (x: Int) -> Int = x + v
            println(scale(4))
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "10\n9\nempty\n105\n")
    }

    func testNEG_closureDisallowedCapturesAndEscape() {
        // Copying owned Tier 2 closure
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            let p: single mut ptr Int := 1
            let c := fn [take p] () -> Int = p
            let _c2 := c
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Capturing `!NoDeinit` in closure
        SoundnessTestSupport.assertCompileError("""
        struct Res { id: Int, deinit {} }
        fn main() {
            let r := Res(id: 1)
            let c := fn [r] () -> Int = r.id
            let _ := c()
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.contains("cannot capture non-copyable value 'r'"), "Unexpected message: \(msg)")
        }

        // Taking captured single ptr inside closure body
        SoundnessTestSupport.assertCompileError("""
        fn eat(take p: single mut ptr Int) {}
        fn main() {
            let p: single mut ptr Int := 1
            let c := fn [take p] () { eat(take p) }
            c()
        }
        """) { err in
            guard case .closureError = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
        }

        // Escaping `view` closure via return
        SoundnessTestSupport.assertCompileError("""
        fn bad() -> view () -> Int {
            let x := 1
            let v: view Int := x
            return fn [v] () -> Int = v
        }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Passing a named `CallableMut` variable to `invocation` without `take` is rejected in v2
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            var f := fn [var c := 0] () -> Int {
                c := c + 1
                return c
            }
            let _inv := invocation f()
        }
        """) { err in
            guard case .invalidInvocation = err.kind else {
                return XCTFail("Expected invalidInvocation, got \(err)")
            }
        }
    }

    // MARK: - 3. `take` × Statement-Only `match` & Refutable Tuple Patterns

    func testRUN_consumingMatchTestBeforeMoveReverseDropAndTryInGuard() async throws {
        let source = """
        open std.convert { intToString }
        struct Res {
            id: Int
            deinit { println("d:" ++ intToString(self.id)) }
        }

        fn makePair(a: Int, b: Int) -> (Optional<Res>, Int) {
            return (Some(Res(id: a)), b)
        }

        fn checkGuard(x: Int) -> Result<Bool, String> {
            if x == 9 { return Err("guard_err") }
            return Ok(true)
        }

        fn runGuard(x: Int) -> Result<Int, String> {
            match (Res(id: 77), x) {
                (_, n) if try checkGuard(n) => { return Ok(n) }
                _ => { return Ok(0) }
            }
        }

        fn main() {
            // Test-before-move: first arm fails `.1 == 0`, so Res(1) stays intact for second arm!
            match makePair(1, 2) {
                (Some(r), 0) => { println("bad:" ++ intToString(r.id)) }
                (Some(r), _) => { println("ok:" ++ intToString(r.id)) }
                (None, _) => { println("none") }
            }

            // Wildcard reverse-order drop on rvalue tuple
            match (Res(id: 10), Res(id: 20)) {
                (_, _) => { println("body") }
            }

            // Regression: `try` inside `match` guard unwinds non-pointer consuming rvalue subject without leak
            match runGuard(9) {
                Err(e) => { println("e:" ++ e) }
                Ok(_) => { println("bad") }
            }
        }
        """
        let res = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(res.stdout, "ok:1\nd:1\nd:20\nd:10\nbody\nd:77\ne:guard_err\n")
    }

    func testNEG_matchGuardMovePartialMoveVarOnBareLocalAndExprPosition() {
        // `if` guard on consuming move arm
        SoundnessTestSupport.assertCompileError("""
        struct Res { id: Int, deinit {} }
        fn main() {
            match (Some(Res(id: 1)), 2) {
                (Some(r), n) if n == 2 => { let _ := r.id }
                _ => {}
            }
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Partial-arm `take` leaves `p` moved after match
        SoundnessTestSupport.assertCompileError("""
        struct Box { v: Int }
        fn eat(take p: single mut ptr Box) {}
        fn f(flag: Bool) -> Int {
            let p: single mut ptr Box := Box(v: 1)
            var o: Optional<Int> := None
            if flag { o := Some(1) }
            match o {
                Some(_) => { eat(take p) }
                None => {}
            }
            return p.v
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("moved"), msg)
        }

        // Regression: `Some(var v)` on bare `view Int`
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            let x := 1
            let vx: view Int := x
            let opt: Optional<view Int> := Some(vx)
            match opt {
                Some(var v) => { v := vx }
                None => {}
            }
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // `match` in expression position
        SoundnessTestSupport.assertParseError("""
        fn main() {
            let x := match true { true => { 1 }, false => { 2 } }
        }
        """, messageContaining: "match")
    }

    // MARK: - 4. Destructive `take`, loops (incl. `break` edge), & partial-move boundaries

    func testNEG_loopMoveBreakEdgePartialMoveAndFreezingSync() {
        // Regression: `take p` inside `if` followed by `break` in loop -> use-after-move post-loop
        SoundnessTestSupport.assertCompileError("""
        struct Box { v: Int }
        fn eat(take p: single mut ptr Box) {}
        fn f(flag: Bool) -> Int {
            let p: single mut ptr Box := Box(v: 1)
            var i := 0
            while i < 2 {
                if flag {
                    eat(take p)
                    break
                }
                i := i + 1
            }
            return p.v
        }
        fn main() {}
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("moved"), msg)
        }

        // Partial move `take s.field` on non-Optional single ptr field
        SoundnessTestSupport.assertCompileError("""
        struct Holder { p: single mut ptr Int }
        fn eat(take p: single mut ptr Int) {}
        fn main() {
            var h := Holder(p: 1)
            eat(take h.p)
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Destructive `take` inside `@effects(Pure)`
        SoundnessTestSupport.assertCompileError("""
        @effects(Pure)
        fn bad(opt: mut Optional<single mut ptr Int>) -> Optional<single mut ptr Int> {
            return take opt
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
        }

        // Destructive `take` on Copyable `Optional<(Int, Int)>`
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            var opt: Optional<(Int, Int)> := None
            let _ := take opt
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }

        // Immutable `let Optional<T>` performs a whole-value move, marking `opt` Moved
        SoundnessTestSupport.assertCompileError("""
        fn main() {
            let opt: Optional<(single mut ptr Int, Int)> := None
            let _ := take opt
            let _ := opt.isNone()
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
            XCTAssertTrue(msg.contains("use of moved variable 'opt' after 'take'"), "Unexpected error: \(msg)")
        }

        // Freezing `single mut ptr` holding reachable `sync mut ptr` to `single const ptr`
        SoundnessTestSupport.assertCompileError("""
        synchronized object Counter { public fn get() -> Int = 1 }
        fn main() {
            let p: single mut ptr Array<sync mut ptr Counter> := [Counter()]
            let _q: single const ptr Array<sync mut ptr Counter> := take p
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError, got \(err)")
            }
        }
    }
}
