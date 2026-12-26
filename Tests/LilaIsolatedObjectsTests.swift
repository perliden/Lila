import XCTest
@testable import LilaCompiler

final class LilaIsolatedObjectsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertIsolationError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .isolationError(let msg) = typedErr.kind else {
                XCTFail("Expected isolationError, got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected isolationError containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertPointerError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .pointerError(let msg) = typedErr.kind else {
                XCTFail("Expected pointerError, got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected pointerError containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. Whole-Object `isolated object` Semantics & Visibility

    func testIsolatedObjectDefaultsPublicLetFrozenAndNonCopyability() async throws {
        let source = """
        open std.collections

        struct Config {
            limit: Int
            label: String
        }

        isolated object Vault<T: Frozen> {
            public let tag: T
            public let sharedCfg: multiple const ptr Config
            var items: Array<Int> := []
            var cfgCopy: multiple const ptr Config

            public fn init(tag: T, cfg: multiple const ptr Config) {
                self.tag := tag
                self.sharedCfg := cfg
                self.cfgCopy := cfg
                self.items.add(cfg.limit)
            }

            // Omitted visibility defaults to `isolated`
            mutating fn appendScaled(n: Int) {
                self.items.add(n * self.cfgCopy.limit)
            }

            fn internalSum() -> Int {
                var total := 0
                for x in self.items {
                    total := total + x
                }
                return total
            }

            public mutating fn record(n: Int) {
                self.appendScaled(n)
            }

            public fn total() -> Int = self.internalSum()

            public fn matchesTag(other: view Vault<T>) -> Bool {
                // public let fields are deeply immutable and readable on `other`
                return self.tag == other.tag and self.sharedCfg.limit == other.sharedCfg.limit
            }
        }

        fn inspectReadOnly(take v: single const ptr Vault<String>) -> Int {
            return v.total() + v.sharedCfg.limit
        }

        fn main() {
            let cfg: multiple const ptr Config := Config(limit: 10, label: "prod")
            var v1 := Vault<String>("alpha", cfg)
            let v2 := Vault<String>("alpha", cfg)
            v1.record(3)
            println(v1.tag)
            println(v1.total())
            println(v1.matchesTag(v2))

            var heapVault: single mut ptr Vault<String> := Vault<String>("beta", cfg)
            heapVault.record(4)
            let roVault: single const ptr Vault<String> := take heapVault
            println(roVault.tag)
            println(inspectReadOnly(take roVault))
        }
        """
        let output = try await run(source)
        XCTAssertEqual(output, "alpha\n40\ntrue\nbeta\n60\n")
    }

    func testIsolatedObjectVisibilityAndLegacyPtrRejections() async {
        // private field rejected
        await assertIsolationError("""
        isolated object Bad { private var x: Int := 0 }
        fn main() {}
        """, containing: "private")

        // private let rejected
        await assertIsolationError("""
        isolated object Bad { private let x: Int := 0 }
        fn main() {}
        """, containing: "private")

        // public var rejected
        await assertIsolationError("""
        isolated object Bad { public var x: Int := 0 }
        fn main() {}
        """, containing: "public")

        // public let with non-Frozen type rejected (concrete and unconstrained generic)
        await assertIsolationError("""
        isolated object Bad {
            public let p: single mut ptr Int := 1
        }
        fn main() {}
        """, containing: "Frozen")

        await assertIsolationError("""
        isolated object Bad<T> {
            public let item: T
            public fn init(item: T) { self.item := item }
        }
        fn main() {}
        """, containing: "Frozen")

        // private method rejected
        await assertIsolationError("""
        isolated object Bad {
            var x: Int := 0
            private fn helper() -> Int = self.x
        }
        fn main() {}
        """, containing: "private")

        // private fn init rejected
        await assertIsolationError("""
        isolated object Bad {
            var x: Int := 0
            private fn init() { self.x := 1 }
        }
        fn main() {}
        """, containing: "private")

        // omitted-visibility and private operators rejected on isolated object
        await assertIsolationError("""
        isolated object Bad {
            public let x: Int
            operator ==(a: Self, b: Self) -> Bool = a.x == b.x
        }
        fn main() {}
        """, containing: "operator")

        await assertIsolationError("""
        isolated object Bad {
            public let x: Int
            private operator ==(a: Self, b: Self) -> Bool = a.x == b.x
        }
        fn main() {}
        """, containing: "operator")

        // Non-copyability by default: copying a local isolated object variable is rejected
        await assertPointerError("""
        isolated object Pin {
            var x: Int := 1
        }
        fn main() {
            let a := Pin(x: 1)
            let b := a
        }
        """, containing: "non-copyable")

        // single const ptr to isolated object rejects mutating methods
        await assertPointerError("""
        isolated object Counter {
            var x: Int := 0
            public mutating fn bump() { self.x := self.x + 1 }
        }
        fn main() {
            let c: single const ptr Counter := Counter(x: 0)
            c.bump()
        }
        """, containing: "read-only")

        // Legacy `isolated ptr T` syntax is removed and rejected at parse time
        await assertThrowsAsync(try await run("""
        struct Node { v: Int }
        isolated object Bad { var p: isolated ptr Node := Node(v: 1) }
        fn main() {}
        """)) { err in
            guard let parseErr = err as? LilaParseError else {
                XCTFail("Expected LilaParseError, got: \(err)")
                return
            }
            XCTAssertTrue("\(parseErr)".contains("isolated ptr"), "Unexpected parse error: \(parseErr)")
        }

        // isolated object does not satisfy Frozen (cannot be placed behind multiple const ptr)
        await assertPointerError("""
        isolated object Iso { var x: Int := 1 }
        fn main() {
            let _: multiple const ptr Iso := Iso(x: 1)
        }
        """, containing: "multiple const ptr")
    }

    // MARK: - 2. `isolated` Methods Across Object Kinds

    func testIsolatedMethodsAcrossObjectKindsAndSelfOnlyRules() async throws {
        let validSource = """
        open std.collections

        object Plain {
            var count: Int := 0
            public fn init(seed: Int) {
                self.count := seed
                self.addDelta(2)
            }
            isolated mutating fn addDelta(d: Int) {
                self.count := self.count + d
            }
            isolated fn read() -> Int = self.count
            public fn value() -> Int = self.read()
        }

        local object LocalHolder {
            var buf: view Array<Int>
            public fn init(xs: view Array<Int>) {
                self.buf := xs
            }
            @lifetime(self)
            isolated fn peekFirst() -> view Int = self.buf.at(0)
            @lifetime(self)
            public fn first() -> view Int = self.peekFirst()
        }

        fn main() {
            let p := Plain(10)
            println(p.value())

            let xs := [77, 88]
            let lh := LocalHolder(xs)
            println(lh.first())
        }
        """
        try await assertEqualAsync(try await run(validSource), "12\n77\n")

        // Reject calling isolated method on another instance (`other.helper()`)
        await assertIsolationError("""
        object Box {
            var x: Int := 1
            isolated fn helper() -> Int = self.x
            public fn steal(other: Box) -> Int = other.helper()
        }
        fn main() {}
        """, containing: "self")

        // Reject calling isolated method via chained path (`self.child.helper()`)
        await assertIsolationError("""
        object Node {
            var x: Int := 1
            var child: Optional<single mut ptr Node> := None
            isolated fn helper() -> Int = self.x
            public fn bad() -> Int {
                match self.child {
                    Some(c) => { return c.helper() }
                    None => { return 0 }
                }
            }
        }
        fn main() {}
        """, containing: "self")

        // Reject calling isolated method from outside the object
        await assertIsolationError("""
        object Box {
            var x: Int := 1
            isolated fn helper() -> Int = self.x
        }
        fn main() {
            let b := Box(x: 1)
            println(b.helper())
        }
        """, containing: "self")

        // Reject calling isolated method from operator body on parameter
        await assertIsolationError("""
        object Box {
            public let x: Int
            isolated fn helper() -> Int = self.x
            public operator +(a: Self, b: Self) -> Int = a.helper() + b.x
        }
        fn main() {}
        """, containing: "self")

        // Reject calling self.isolatedHelper() in fn init before all fields are definitely initialized
        await assertThrowsAsync(try await run("""
        object Box {
            var a: Int
            var b: Int
            public fn init() {
                self.a := 1
                let _ := self.helper()
                self.b := 2
            }
            isolated fn helper() -> Int = self.a
        }
        fn main() {}
        """)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .selfUsedBeforeInit = typedErr.kind else {
                XCTFail("Expected selfUsedBeforeInit, got: \(err)")
                return
            }
        }

        // Reject isolated method satisfying a typespec requirement
        await assertThrowsAsync(try await run("""
        typespec Readable = object {
            fn read() -> Int
        }
        object Impl implements Readable {
            var x: Int := 5
            isolated fn read() -> Int = self.x
        }
        fn main() {}
        """)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .conformanceViolation = typedErr.kind else {
                XCTFail("Expected conformanceViolation, got: \(err)")
                return
            }
        }
    }

    // MARK: - 3. `multiple const ptr T` in `isolated` Fields (Part 2A Relaxation)

    func testMultipleConstPtrAllowedInIsolatedFieldsAcrossAllObjectKinds() async throws {
        let source = """
        struct SharedCfg { scale: Int }
        struct Box { val: Int }

        object PlainObj {
            var cfg: multiple const ptr SharedCfg
            public fn getScale() -> Int = self.cfg.scale
        }

        local object LocalObj {
            var cfg: multiple const ptr SharedCfg
            var anchor: view Box
            public fn read() -> Int = self.cfg.scale + self.anchor.val
        }

        isolated object IsoObj {
            var cfg: multiple const ptr SharedCfg
            public fn readCfg() -> multiple const ptr SharedCfg = self.cfg
        }

        @sideEffects(Contained)
        synchronized object SyncObj {
            var cfg: multiple const ptr SharedCfg
            public fn readScale() -> Int = self.cfg.scale
        }

        fn main() {
            let cfg: multiple const ptr SharedCfg := SharedCfg(scale: 9)
            let p := PlainObj(cfg: cfg)
            let x := Box(val: 1)
            let l := LocalObj(cfg: cfg, anchor: x)
            let iso := IsoObj(cfg: cfg)
            let s := SyncObj(cfg: cfg)
            println(p.getScale())
            println(l.read())
            println(iso.readCfg().scale)
            println(s.readScale())
        }
        """
        try await assertEqualAsync(try await run(source), "9\n10\n9\n9\n")
    }

    // MARK: - 4. `@lifetime(...)` View Returns on `isolated object` & Object-Level `where`

    func testIsolatedObjectLifetimesAndObjectLevelWhere() async throws {
        let source = """
        open std.collections

        struct Payload {
            score: Int
        }

        isolated object IsoBuffer {
            var payload: Payload
            var items: Array<Payload>
            var internal: SecretState

            public fn init(score: Int, first: Int) {
                self.payload := Payload(score: score)
                self.items := [Payload(score: first), Payload(score: first + 10)]
                self.internal := SecretState(tag: score * 2)
            }

            @lifetime(self)
            public fn peekPayload() -> view Payload {
                return self.payload
            }

            @lifetime(mut self)
            public mutating fn peekPayloadMut() -> mut Payload {
                let m: mut Payload := mut self.payload
                return m
            }

            @lifetime(self)
            public fn asSlice() -> local Slice<Payload> {
                return self.items.asSlice()
            }

            @lifetime(self)
            isolated fn borrowSecret() -> view SecretState {
                return self.internal
            }

            @lifetime(mut self)
            isolated mutating fn borrowSecretMut() -> mut SecretState {
                let m: mut SecretState := mut self.internal
                return m
            }

            public mutating fn bumpSecret(delta: Int) {
                let m := self.borrowSecretMut()
                m.tag := m.tag + delta
            }

            public fn readSecret() -> Int {
                let v := self.borrowSecret()
                return v.tag
            }

            @lifetime(copy target)
            public fn forwardView(target: view Payload) -> view Payload {
                return target
            }

            @lifetime(immortal)
            public fn immortalLabel() -> local StringSlice = std.string.asSlice("iso-buffer")

            public fn sumItems() -> Int {
                var total := 0
                for view x in self.asSlice() {
                    total := total + x.score
                }
                return total
            }
        } where {
            struct SecretState {
                tag: Int
            }
        }

        fn main() {
            var buf := IsoBuffer(5, 100)
            println(buf.immortalLabel().toString())
            println(buf.forwardView(buf.peekPayload()).score)
            if true {
                let p := buf.peekPayload()
                println(p.score)
            }
            if true {
                let pm := buf.peekPayloadMut()
                pm.score := 25
            }
            println(buf.peekPayload().score)
            println(buf.sumItems())
            buf.bumpSecret(7)
            println(buf.readSecret())

            let heapRo: single const ptr IsoBuffer := IsoBuffer(3, 50)
            println(heapRo.peekPayload().score)
        }
        """
        try await assertEqualAsync(try await run(source), "iso-buffer\n5\n5\n25\n210\n17\n3\n")

        // Borrow lock conflict: cannot mutate isolated object while peekPayload() view is in scope
        await assertPointerError("""
        struct Payload { score: Int }
        isolated object IsoBuffer {
            var payload: Payload
            public fn init(s: Int) { self.payload := Payload(score: s) }
            @lifetime(self)
            public fn peek() -> view Payload = self.payload
            public mutating fn setScore(s: Int) { self.payload := Payload(score: s) }
        }
        fn main() {
            var b := IsoBuffer(1)
            let p := b.peek()
            b.setScore(2)
            println(p.score)
        }
        """, containing: "borrow")

        // Object-level where field & explicit-init rejections across all object kinds
        let whereFieldAndInitErrors: [(String, String)] = [
            // public field exposes where type
            ("""
            isolated object Bad {
                public let h: Helper
                public fn init() { self.h := Helper(v: 1) }
            } where struct Helper { v: Int }
            fn main() {}
            """, "field h"),
            // where-typed field without explicit fn init (even with default value)
            ("""
            isolated object Bad {
                var h: Helper := Helper(v: 1)
            } where struct Helper { v: Int }
            fn main() {}
            """, "explicit 'fn init'"),
            // where alias field without explicit fn init
            ("""
            object Bad {
                var n: LocalAlias := 1
            } where alias LocalAlias = Int
            fn main() {}
            """, "explicit 'fn init'"),
        ]
        for (bad, needle) in whereFieldAndInitErrors {
            await assertPointerError(bad, containing: needle)
        }

        // Non-isolated signatures exclude object-level where types from scope
        let whereSignatureErrors: [String] = [
            // where type in public method returning view
            """
            isolated object Bad {
                var h: Helper
                public fn init() { self.h := Helper(v: 1) }
                @lifetime(self)
                public fn peek() -> view Helper = self.h
            } where struct Helper { v: Int }
            fn main() {}
            """,
            // where type in private fn init
            """
            object Bad {
                var h: Helper
                private fn init(h: Helper) { self.h := h }
            } where struct Helper { v: Int }
            fn main() {}
            """,
            // where type in operator signature
            """
            object Bad {
                public let x: Int
                public fn init(x: Int) { self.x := x }
                public operator +(a: Self, b: Helper) -> Int = a.x + b.v
            } where struct Helper { v: Int }
            fn main() {}
            """,
            // where type in associated type binding
            """
            typespec HasItem = object {
                type Item
            }
            object Bad implements HasItem {
                type Item = Helper
                var x: Int := 0
            } where struct Helper { v: Int }
            fn main() {}
            """,
        ]
        for bad in whereSignatureErrors {
            await assertThrowsAsync(try await run(bad)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .undefinedType(let name) = typedErr.kind else {
                    XCTFail("Expected undefinedType, got: \(err)")
                    return
                }
                XCTAssertEqual(name, "Helper")
            }
        }
    }

    // MARK: - 5. `NoDeinit`, `Frozen`, Reflection & `std.threads`

    func testNoDeinitFrozenReflectionAndThreadsTransferability() async throws {
        let source = """
        isolated object NoDeinitIso {
            public let id: Int
            var count: Int := 0

            public fn init(id: Int, start: Int) {
                self.id := id
                self.count := start
            }

            public mutating fn add(n: Int) {
                self.count := self.count + n
            }

            public fn read() -> Int = self.count
        }

        isolated object WithDeinitIso {
            var v: Int := 0
            deinit {}
        }

        object PlainObj {
            var v: Int := 0
        }

        fn requireNoDeinit<T: NoDeinit>(x: view T) -> Bool = true

        fn worker(take p: single mut ptr NoDeinitIso, delta: Int) -> single const ptr NoDeinitIso {
            p.add(delta)
            return take p
        }

        fn readWorker(take p: single const ptr NoDeinitIso) -> Int {
            return p.id + p.read()
        }

        fn main() {
            comptime {
                assert(reflect.isIsolated(NoDeinitIso) == true, "NoDeinitIso isIsolated")
                assert(reflect.isIsolated(WithDeinitIso) == true, "WithDeinitIso isIsolated")
                assert(reflect.isObject(NoDeinitIso) == true, "NoDeinitIso isObject")
                assert(reflect.kind(NoDeinitIso) == "object", "NoDeinitIso kind")
                assert(reflect.isIsolated(PlainObj) == false, "PlainObj is not isolated")
                assert(reflect.isIsolated(Int) == false, "Int is not isolated")

                assert(reflect.isNoDeinit(NoDeinitIso) == true, "NoDeinitIso isNoDeinit")
                assert(reflect.hasDeinit(NoDeinitIso) == false, "NoDeinitIso hasDeinit")
                assert(reflect.isNoDeinit(WithDeinitIso) == false, "WithDeinitIso isNoDeinit")
                assert(reflect.hasDeinit(WithDeinitIso) == true, "WithDeinitIso hasDeinit")
                assert(reflect.isFrozen(NoDeinitIso) == false, "NoDeinitIso not Frozen")

                let fields := reflect.fields(NoDeinitIso)
                assert(fields[0].isIsolated() == false, "public let field isIsolated() == false")
                assert(fields[1].isIsolated() == true, "isolated var field isIsolated() == true")
            }

            let localIso := NoDeinitIso(1, 5)
            println(requireNoDeinit(localIso))

            var ptrIso: single mut ptr NoDeinitIso := NoDeinitIso(7, 10)
            comptime {
                let rt := reflect.typeOf(single mut ptr NoDeinitIso)
                assert(reflect.isIsolated(reflect.pointee(rt)) == true, "pointee ReflectType handle isIsolated")
            }

            let h := std.threads.launch(invocation worker(take ptrIso, 32))
            let finished := std.threads.join(take h)
            println(finished.id)
            println(finished.read())

            let roH := std.threads.launch(invocation readWorker(take finished))
            println(std.threads.join(take roH))
        }
        """
        try await assertEqualAsync(try await run(source), "true\n7\n42\n49\n")

        // Bare isolated object cannot cross invocations or std.threads.launch
        await assertThrowsAsync(try await run("""
        isolated object Iso { var v: Int := 0 }
        fn makeIso() -> Iso = Iso(v: 1)
        fn main() {
            let _ := std.threads.launch(invocation makeIso())
        }
        """)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .isolationError(let msg) = typedErr.kind else {
                XCTFail("Expected isolationError, got: \(err)")
                return
            }
            XCTAssertTrue(msg.contains("cannot be returned from an invocation"))
        }

        // single mut ptr to isolated object containing non-transferable LiThreadHandle is rejected
        await assertThrowsAsync(try await run("""
        isolated object BadIso {
            var h: single const ptr LiThreadHandle<Int>
            public fn init(take h: single const ptr LiThreadHandle<Int>) { self.h := take h }
        }
        @sideEffects(Pure) fn unit() -> Int = 1
        fn takeBad(take b: single mut ptr BadIso) -> Int = 0
        fn main() {
            let h := std.threads.launch(invocation unit())
            var b: single mut ptr BadIso := BadIso(take h)
            let _ := std.threads.launch(invocation takeBad(take b))
        }
        """)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .comptimeError = typedErr.kind else {
                XCTFail("Expected comptimeError, got: \(err)")
                return
            }
        }
    }
}
