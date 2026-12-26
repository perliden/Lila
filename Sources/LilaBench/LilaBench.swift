import Foundation
import LilaCompiler
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct BenchUnit {
    let name: String
    let files: [LilaSourceFile]
}

enum BenchPhase: String, CaseIterable {
    case parse
    case resolve
    case check
    case ir
    case bytecode
    case c
    case emitC = "emit-c"
    case run
    case build
    case replInit = "repl-init"
}

struct BenchOptions {
    var corpus = "examples"
    var phase = BenchPhase.check
    var iterations = 3
    var warmup = 1
    var cacheEnabled = true
    var digest = false
    var json = false
    var profile = false
    var unitFilter: String? = nil
    var unitExact: String? = nil
    var freshProcess = false
    var internalOne = false
    var preflight = true
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("lila-bench: " + message + "\n").utf8))
    exit(2)
}

private func parseOptions(_ args: [String]) -> BenchOptions {
    var options = BenchOptions()
    var index = 0
    while index < args.count {
        let arg = args[index]
        index += 1
        func value() -> String {
            guard index < args.count else { fail("missing value for \(arg)") }
            let value = args[index]
            index += 1
            return value
        }
        switch arg {
        case "--corpus":
            options.corpus = value()
        case "--phase":
            let raw = value()
            guard let phase = BenchPhase(rawValue: raw) else {
                fail("unknown phase '\(raw)' (expected \(BenchPhase.allCases.map(\.rawValue).joined(separator: ", ")))")
            }
            options.phase = phase
        case "--iterations":
            guard let n = Int(value()), n > 0 else { fail("--iterations must be a positive integer") }
            options.iterations = n
        case "--warmup":
            guard let n = Int(value()), n >= 0 else { fail("--warmup must be a non-negative integer") }
            options.warmup = n
        case "--cache":
            let raw = value()
            switch raw {
            case "on": options.cacheEnabled = true
            case "off": options.cacheEnabled = false
            default: fail("--cache expects 'on' or 'off'")
            }
        case "--digest":
            options.digest = true
        case "--json":
            options.json = true
        case "--profile":
            options.profile = true
        case "--unit":
            options.unitFilter = value()
        case "--unit-exact":
            options.unitExact = value()
        case "--fresh-process":
            options.freshProcess = true
        case "--internal-one":
            options.internalOne = true
        case "--preflight":
            let raw = value()
            switch raw {
            case "on": options.preflight = true
            case "off": options.preflight = false
            default: fail("--preflight expects 'on' or 'off'")
            }
        case "--help", "-h":
            print("""
            usage: lila-bench [--corpus examples|hot-generics|large-program|generic-heavy|where-heavy|deep-expressions]
                              [--phase parse|resolve|check|ir|bytecode|c|emit-c|run|build|repl-init]
                              [--iterations N] [--warmup N] [--cache on|off] [--preflight on|off]
                              [--digest] [--profile] [--unit <substring>] [--fresh-process] [--json]
            """)
            exit(0)
        default:
            fail("unknown argument '\(arg)'")
        }
    }
    return options
}

private func exampleUnits() -> [BenchUnit] {
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let examplesURL = cwd.appendingPathComponent("Examples")
    guard FileManager.default.fileExists(atPath: examplesURL.path) else {
        fail("missing Examples/ directory at \(examplesURL.path)")
    }
    var units: [BenchUnit] = []
    let urls = LilaModuleLoader.discoverLilaFiles(in: examplesURL)
    let multiDir = examplesURL.appendingPathComponent("multi_file_modules").standardizedFileURL.path + "/"
    let multiURLs = urls.filter { $0.path.hasPrefix(multiDir) }
    for url in urls where !url.path.hasPrefix(multiDir) {
        do {
            let source = try String(contentsOf: url, encoding: .utf8)
            let relative = url.path.hasPrefix(cwd.path + "/") ? String(url.path.dropFirst(cwd.path.count + 1)) : url.path
            units.append(BenchUnit(name: relative, files: [LilaSourceFile(name: url.lastPathComponent, source: source, filePath: url.path)]))
        } catch {
            fail("failed reading \(url.path): \(error)")
        }
    }
    if !multiURLs.isEmpty {
        do {
            let loaded = try LilaModuleLoader.loadSourceFiles(from: [examplesURL.appendingPathComponent("multi_file_modules").path])
            units.append(BenchUnit(name: "Examples/multi_file_modules (group)", files: loaded.files))
        } catch {
            fail("failed loading multi_file_modules: \(error)")
        }
    }
    return units
}

private func hotGenericUnits() -> [BenchUnit] {
    let snippets: [(String, String)] = [
        ("Array<Int>", "fn main() { var a: Array<Int> := [1, 2, 3]; a.add(4); println(a.count()) }"),
        ("Array<Int> sort", "open std.collections { sort }\nfn main() { var a: Array<Int> := [3, 1, 2]; sort(a); println(a[0]) }"),
        ("String", "open std.string\nfn main() { let s := \"hello\" ++ \" \" ++ \"world\"; println(s) }"),
        ("Channel<Int>", """
        open std.channels { channel }
        fn main() {
            let (tx, rx) := channel.bounded<Int>(2)
            let _ := tx.trySend(1)
            println(tx.isClosed())
        }
        """),
        ("Pipe<Int>", """
        open std.parallel.pipe as pipe
        open std.channels { RecvResult, SendResult }
        open std.collections { Array }
        @sideEffects(Pure)
        fn inc(x: Int) -> Int = x + 1
        fn main() {
            var raw: single mut ptr Array<Int> := Array<Int>()
            raw.add(1)
            raw.add(2)
            let results := take raw
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(inc)
                |> pipe.collect()
            println(results.count())
        }
        """),
    ]
    return snippets.map { name, source in
        BenchUnit(name: name, files: [LilaSourceFile(name: name + ".lila", source: source)])
    }
}

private func largeProgramUnits() -> [BenchUnit] {
    let count = 120
    var source = ""
    for i in 0..<count {
        source += "fn f\(i)(x: Int) -> Int = x + \((i % 11) + 1)\n"
    }
    source += "fn main() {\n    var total: Int := 0\n"
    for i in 0..<count {
        source += "    total := total + f\(i)(\(i))\n"
    }
    source += "    println(total)\n}\n"
    return [BenchUnit(name: "large-program/\(count)-functions", files: [LilaSourceFile(name: "large.lila", source: source)])]
}

private func genericHeavyUnits() -> [BenchUnit] {
    let source = """
    struct Box<T> {
        value: T
    }
    struct Pair<A, B> {
        first: A
        second: B
    }
    fn identity<T>(x: T) -> T = x
    fn makePair<A, B>(a: A, b: B) -> Pair<A, B> = Pair<A, B>(first: a, second: b)
    fn main() {
        let p := makePair<Int, String>(1, "one")
        let q := makePair<String, Bool>("flag", true)
        let a := Box<Int>(value: identity(p.first))
        let b := Box<String>(value: q.first)
        let c := Box<Bool>(value: identity(q.second))
        let d := Box<Float64>(value: 1.5)
        let e := Box<Pair<Int, String>>(value: p)
        println(a.value + e.value.first)
        println(b.value)
        println(c.value)
        println(d.value)
    }
    """
    return [BenchUnit(name: "generic-heavy", files: [LilaSourceFile(name: "generic_heavy.lila", source: source)])]
}

private func whereHeavyUnits() -> [BenchUnit] {
    let count = 80
    var source = ""
    for i in 0..<count {
        source += "fn w\(i)(x: Int) -> Int = helper\(i)(x) + 1 where fn helper\(i)(v) = v * 2 + \(i % 7)\n"
    }
    source += "fn main() {\n    var total: Int := 0\n"
    for i in 0..<count {
        source += "    total := total + w\(i)(\(i))\n"
    }
    source += "    println(total)\n}\n"
    return [BenchUnit(name: "where-heavy/\(count)-where-functions", files: [LilaSourceFile(name: "where_heavy.lila", source: source)])]
}

private func deepExpressionUnits() -> [BenchUnit] {
    let terms = (1...240).map { String($0) }.joined(separator: " + ")
    let source = """
    fn main() {
        let value: Int := \(terms)
        println(value)
    }
    """
    return [BenchUnit(name: "deep-expressions/240-term-add", files: [LilaSourceFile(name: "deep.lila", source: source)])]
}

private func units(for corpus: String) -> [BenchUnit] {
    switch corpus {
    case "examples": return exampleUnits()
    case "hot-generics": return hotGenericUnits()
    case "large-program": return largeProgramUnits()
    case "generic-heavy": return genericHeavyUnits()
    case "where-heavy": return whereHeavyUnits()
    case "deep-expressions": return deepExpressionUnits()
    default:
        fail("unknown corpus '\(corpus)'")
    }
}

private func parseFiles(_ files: [LilaSourceFile]) throws -> [LilaParsedFile] {
    try files.map { file in
        let fileName = file.filePath ?? file.name
        let (statements, spans, tokens) = try parseLilaWithSpans(source: file.source, fileName: fileName)
        return LilaParsedFile(
            name: file.name,
            statements: statements,
            filePath: file.filePath,
            spans: spans,
            source: file.source,
            tokens: tokens
        )
    }
}

private func runPhase(
    _ phase: BenchPhase,
    unit: BenchUnit
) async throws -> (digest: String, warnings: Int) {
    switch phase {
    case .parse:
        let parsed = try parseFiles(unit.files)
        return ("\(parsed.reduce(0) { $0 + $1.statements.count })", 0)
    case .resolve:
        let parsed = try parseFiles(unit.files)
        let resolved = try LilaModuleSystem.compileFiles(parsed, requireEntryFile: true)
        return (
            "\(resolved.otherDeclStmts.count):\(resolved.moduleConstStmts.count):\(resolved.entryGlobalStmts.count)",
            resolved.warnings.count
        )
    case .check:
        let parsed = try parseFiles(unit.files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsed,
            requireEntryFile: true,
            buildMode: .debug
        )
        let digest = "\(checked.statements.count):\(checked.lowered.statements.count)"
        return (digest, checked.warnings.count)
    case .ir:
        let parsed = try parseFiles(unit.files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsed,
            requireEntryFile: true,
            buildMode: .debug
        )
        var keyed = checked.lowered
        let contentIdentity = keyed.materializeCacheKeys()
        let ir = try LilaIRLowerer.lowerProgram(
            checked.lowered,
            precomputedContentIdentity: contentIdentity
        )
        return (String(LilaStableHashCompat.hash(ir.dump())), checked.warnings.count)
    case .bytecode:
        let parsed = try parseFiles(unit.files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsed,
            requireEntryFile: true,
            buildMode: .debug
        )
        var keyed = checked.lowered
        let contentIdentity = keyed.materializeCacheKeys()
        let ir = try LilaIRLowerer.lowerProgram(
            checked.lowered,
            precomputedContentIdentity: contentIdentity
        )
        let bc = LilaBytecodeCompiler.compile(ir, cacheKey: keyed.cacheKey)
        return (String(LilaStableHashCompat.hash(bc.disassemble())), checked.warnings.count)
    case .c:
        let parsed = try parseFiles(unit.files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsed,
            requireEntryFile: true,
            buildMode: .debug
        )
        var keyed = checked.lowered
        let contentIdentity = keyed.materializeCacheKeys()
        let ir = try LilaIRLowerer.lowerProgram(
            checked.lowered,
            precomputedContentIdentity: contentIdentity
        )
        let cSource = try LilaCBackend.emitC(from: ir, cacheKey: keyed.cacheKey)
        return (String(LilaStableHashCompat.hash(cSource)), checked.warnings.count)
    case .emitC:
        let cSource = try LilaCBackend.emitC(files: unit.files)
        return (String(LilaStableHashCompat.hash(cSource)), 0)
    case .run:
        let result = try await LilaRunner.runAndCaptureOutputWithWarnings(files: unit.files)
        return (String(LilaStableHashCompat.hash(result.output)), result.warnings.count)
    case .build:
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("lila-bench-build-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("out")
        try LilaCBackend.compileProgram(files: unit.files, outputURL: binary)
        let data = try Data(contentsOf: binary)
        return ("\(data.count):\(LilaStableHashCompat.hashData(data))", 0)
    case .replInit:
        let (prelude, turn) = try LilaModuleSystem.compileInteractiveTurn([], into: nil)
        let preludeCount = prelude?.otherDeclStmts.count ?? 0
        let warnings = (prelude?.warnings.count ?? 0) + turn.warnings.count
        return ("repl:\(preludeCount):\(turn.otherDeclStmts.count)", warnings)
    }
}

private func peakRSSKilobytes() -> Int? {
    var usage = rusage()
    #if os(Linux)
    let status = getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
    #else
    let status = getrusage(RUSAGE_SELF, &usage)
    #endif
    guard status == 0 else { return nil }
    #if os(macOS)
    return Int(usage.ru_maxrss / 1024)
    #else
    return Int(usage.ru_maxrss)
    #endif
}

private enum LilaStableHashCompat {
    static func hash(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    static func hashData(_ data: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }
}

private func durationMilliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000.0 + Double(duration.components.attoseconds) / 1e15
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

private struct ChildSample {
    let digest: String
    let warnings: Int
    let elapsedMs: Double
}

private func freshProcessSample(
    executablePath: String,
    phase: BenchPhase,
    unit: BenchUnit,
    cacheEnabled: Bool,
    environment: [String: String]
) throws -> ChildSample {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = [
        "--corpus", "custom",
        "--phase", phase.rawValue,
        "--cache", cacheEnabled ? "on" : "off",
        "--iterations", "1",
        "--warmup", "0",
        "--preflight", "off",
        "--internal-one",
        "--unit-exact", unit.name,
    ]
    // The child reconstructs the exact unit from a compact base64 JSON payload.
    let encoder = JSONEncoder()
    let payloadData = try encoder.encode(unit.files.map {
        ["name": $0.name, "source": $0.source, "filePath": $0.filePath ?? ""]
    })
    process.environment = environment.merging(
        ["LILA_BENCH_UNIT_PAYLOAD": payloadData.base64EncodedString()],
        uniquingKeysWith: { _, new in new }
    )
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    let clock = ContinuousClock()
    let start = clock.now
    try process.run()
    process.waitUntilExit()
    let elapsed = durationMilliseconds(start.duration(to: clock.now))
    let stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    guard process.terminationStatus == 0 else {
        let message = String(data: stderr, encoding: .utf8) ?? ""
        throw NSError(
            domain: "LilaBenchFreshProcess",
            code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "child failed for \(unit.name): \(message)"]
        )
    }
    guard let json = try JSONSerialization.jsonObject(with: stdout) as? [String: Any],
          let digest = json["digest"] as? String,
          let warnings = json["warnings"] as? Int
    else {
        throw NSError(
            domain: "LilaBenchFreshProcess",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "invalid child output: \(String(data: stdout, encoding: .utf8) ?? "")"]
        )
    }
    return ChildSample(digest: digest, warnings: warnings, elapsedMs: elapsed)
}

private func decodeCustomUnit(_ encoded: String) throws -> [LilaSourceFile] {
    let data = try XCTUnwrapData(base64Encoded: encoded)
    guard let pairs = try JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
        throw NSError(domain: "LilaBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid unit payload"])
    }
    return pairs.map { dict in
        let path = dict["filePath"] ?? ""
        return LilaSourceFile(
            name: dict["name"] ?? "main.lila",
            source: dict["source"] ?? "",
            filePath: path.isEmpty ? nil : path
        )
    }
}

private func XCTUnwrapData(base64Encoded string: String) throws -> Data {
    guard let data = Data(base64Encoded: string) else {
        throw NSError(domain: "LilaBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid base64 payload"])
    }
    return data
}

@main
struct LilaBench {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data(("lila-bench: \(error)\n").utf8))
            exit(1)
        }
    }

    private static func run() async throws {
        let options = parseOptions(Array(CommandLine.arguments.dropFirst()))
        let executablePath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path

        let allUnits: [BenchUnit]
        if options.corpus == "custom" {
            guard let encoded = ProcessInfo.processInfo.environment["LILA_BENCH_UNIT_PAYLOAD"] else {
                fail("custom corpus requires LILA_BENCH_UNIT_PAYLOAD")
            }
            allUnits = [BenchUnit(name: options.unitExact ?? "<custom>", files: try decodeCustomUnit(encoded))]
        } else {
            allUnits = units(for: options.corpus)
        }
        var selected = allUnits
        if let exact = options.unitExact {
            selected = selected.filter { $0.name == exact }
        }
        if let filter = options.unitFilter {
            selected = selected.filter { $0.name.contains(filter) }
        }
        if selected.isEmpty {
            fail("no units matched the requested corpus/unit filter")
        }

        LilaCompilationCache.shared.setEnabled(options.cacheEnabled)
        if !options.cacheEnabled {
            LilaCompilationCache.shared.reset()
        }

        if options.internalOne {
            guard let unit = selected.first else { fail("no unit for internal run") }
            let result = try await runPhase(options.phase, unit: unit)
            let payload: [String: Any] = [
                "digest": result.digest,
                "warnings": result.warnings,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            FileHandle.standardOutput.write(data)
            return
        }

        var freshCacheRoot: URL? = nil
        if options.freshProcess {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("lila-bench-fresh-cache-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            freshCacheRoot = root
            LilaCompilationCache.shared.setDiskCacheDirectory(root)
            LilaCompilationCache.shared.reset()
        }
        defer {
            if let freshCacheRoot {
                LilaCompilationCache.shared.setDiskCacheDirectory(nil)
                try? FileManager.default.removeItem(at: freshCacheRoot)
            }
        }

        var runnable: [BenchUnit] = []
        var skipped: [String] = []
        if options.preflight || options.freshProcess {
            for unit in selected {
                do {
                    _ = try await runPhase(options.phase, unit: unit)
                    runnable.append(unit)
                } catch {
                    skipped.append(unit.name)
                    FileHandle.standardError.write(Data("lila-bench: skipping \(unit.name): \(error)\n".utf8))
                }
            }
        } else {
            runnable = selected
        }

        var digests: [String: String] = [:]
        var allWarnings = 0
        for _ in 0..<options.warmup {
            for unit in runnable {
                do {
                    let result = try await runPhase(options.phase, unit: unit)
                    if options.digest {
                        digests[unit.name] = result.digest
                    }
                } catch {
                    fail("benchmark failed in \(unit.name): \(error)")
                }
            }
        }

        if options.profile {
            LilaPerformanceProfiler.shared.setEnabled(true)
            LilaPerformanceProfiler.shared.reset()
        }

        var childEnvironment = ProcessInfo.processInfo.environment
        if let freshCacheRoot {
            childEnvironment["LILA_CACHE_DIR"] = freshCacheRoot.path
            childEnvironment.removeValue(forKey: "LILA_DISABLE_DISK_CACHE")
        }
        if options.cacheEnabled {
            childEnvironment.removeValue(forKey: "LILA_DISABLE_CACHE")
        } else {
            childEnvironment["LILA_DISABLE_CACHE"] = "1"
        }

        var samples: [Double] = []
        var totalMs = 0.0
        for _ in 0..<options.iterations {
            for unit in runnable {
                let result: (digest: String, warnings: Int)
                let elapsed: Double
                if options.freshProcess {
                    let sample = try freshProcessSample(
                        executablePath: executablePath,
                        phase: options.phase,
                        unit: unit,
                        cacheEnabled: options.cacheEnabled,
                        environment: childEnvironment
                    )
                    result = (sample.digest, sample.warnings)
                    elapsed = sample.elapsedMs
                } else {
                    let clock = ContinuousClock()
                    let start = clock.now
                    do {
                        result = try await runPhase(options.phase, unit: unit)
                    } catch {
                        fail("benchmark failed in \(unit.name): \(error)")
                    }
                    elapsed = durationMilliseconds(start.duration(to: clock.now))
                }
                samples.append(elapsed)
                totalMs += elapsed
                allWarnings += result.warnings
                if options.digest {
                    let existing = digests[unit.name]
                    if let existing, existing != result.digest {
                        fail("digest mismatch for \(unit.name): \(existing) != \(result.digest)")
                    }
                    digests[unit.name] = result.digest
                }
            }
        }

        let sorted = samples.sorted()
        let stats = LilaCompilationCache.shared.snapshotStats()
        let profileEntries = options.profile ? LilaPerformanceProfiler.shared.snapshot() : []
        let summary = BenchSummary(
            corpus: options.corpus,
            phase: options.phase.rawValue,
            cacheEnabled: options.cacheEnabled,
            iterations: options.iterations,
            units: runnable.count,
            skipped: skipped,
            samples: sorted.count,
            totalMs: totalMs,
            meanMs: sorted.isEmpty ? 0 : totalMs / Double(sorted.count),
            p50Ms: percentile(sorted, 0.5),
            p95Ms: percentile(sorted, 0.95),
            warnings: allWarnings,
            freshProcess: options.freshProcess,
            peakRSSKilobytes: peakRSSKilobytes(),
            stats: stats,
            profile: profileEntries
        )
        if options.json {
            print(summary.jsonString())
        } else {
            print(summary.humanString())
        }
    }
}

private struct BenchSummary {
    let corpus: String
    let phase: String
    let cacheEnabled: Bool
    let iterations: Int
    let units: Int
    let skipped: [String]
    let samples: Int
    let totalMs: Double
    let meanMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let warnings: Int
    let freshProcess: Bool
    let peakRSSKilobytes: Int?
    let stats: LilaCompilationCache.Stats
    let profile: [LilaProfileEntry]

    func humanString() -> String {
        let cache = cacheEnabled ? "on" : "off"
        var lines = """
        corpus=\(corpus) phase=\(phase) cache=\(cache) fresh_process=\(freshProcess) units=\(units) skipped_units=\(skipped.count) iterations=\(iterations) samples=\(samples)
        total_ms=\(String(format: "%.2f", totalMs)) mean_ms=\(String(format: "%.2f", meanMs)) p50_ms=\(String(format: "%.2f", p50Ms)) p95_ms=\(String(format: "%.2f", p95Ms)) warnings=\(warnings) peak_rss_kb=\(peakRSSKilobytes ?? -1)
        cache_stats stdlib_resolution_hits=\(stats.stdlibResolutionHits) stdlib_resolution_misses=\(stats.stdlibResolutionMisses) ir_hits=\(stats.irModuleHits) ir_misses=\(stats.irModuleMisses) ir_chunk_hits=\(stats.irChunkHits) ir_chunk_misses=\(stats.irChunkMisses) ir_chunk_fallbacks=\(stats.irChunkFallbacks) ir_chunk_skipped=\(stats.irChunkSkipped) c_hits=\(stats.cArtifactHits) c_misses=\(stats.cArtifactMisses) stdlib_header_hits=\(stats.stdlibHeaderHits) stdlib_header_misses=\(stats.stdlibHeaderMisses) stdlib_decl_hits=\(stats.stdlibDeclHits) stdlib_decl_misses=\(stats.stdlibDeclMisses) user_decl_hits=\(stats.userDeclHits) user_decl_misses=\(stats.userDeclMisses) type_hits=\(stats.typeSpecializationHits) type_misses=\(stats.typeSpecializationMisses) func_hits=\(stats.functionSpecializationHits) func_misses=\(stats.functionSpecializationMisses) skipped=\(stats.skippedSpecializations) comptime_selector_hits=\(stats.comptimeSelectorHits) comptime_selector_misses=\(stats.comptimeSelectorMisses) comptime_pass_hits=\(stats.comptimePassHits) comptime_pass_misses=\(stats.comptimePassMisses) comptime_decl_hits=\(stats.comptimeDeclHits) comptime_decl_misses=\(stats.comptimeDeclMisses) bytecode_hits=\(stats.bytecodeHits) bytecode_misses=\(stats.bytecodeMisses) checked_program_hits=\(stats.checkedProgramHits) checked_program_misses=\(stats.checkedProgramMisses) parsed_file_hits=\(stats.parsedFileHits) parsed_file_misses=\(stats.parsedFileMisses) evictions=\(stats.evictions) disk_hits=\(stats.diskHits) disk_misses=\(stats.diskMisses) disk_corrupt=\(stats.diskCorrupt) disk_write_failures=\(stats.diskWriteFailures) entries=(resolution:\(stats.stdlibResolutionEntries),ir:\(stats.irModuleEntries),ir_chunk:\(stats.irChunkEntries),c:\(stats.cArtifactEntries),header:\(stats.stdlibHeaderEntries),decl:\(stats.stdlibDeclEntries),userDecl:\(stats.userDeclEntries),type:\(stats.typeSpecializationEntries),func:\(stats.functionSpecializationEntries),comptimeSelector:\(stats.comptimeSelectorEntries),comptimePass:\(stats.comptimePassEntries),comptimeDecl:\(stats.comptimeDeclEntries),bytecode:\(stats.bytecodeEntries),checkedProgram:\(stats.checkedProgramEntries),parsedFile:\(stats.parsedFileEntries))
        """
        if !profile.isEmpty {
            lines += "\n" + LilaPerformanceProfiler.shared.formatReport()
        }
        return lines
    }

    func jsonString() -> String {
        var payload: [String: Any] = [
            "corpus": corpus,
            "phase": phase,
            "cache": cacheEnabled,
            "fresh_process": freshProcess,
            "iterations": iterations,
            "units": units,
            "skipped_units": skipped,
            "samples": samples,
            "total_ms": totalMs,
            "mean_ms": meanMs,
            "p50_ms": p50Ms,
            "p95_ms": p95Ms,
            "warnings": warnings,
            "peak_rss_kb": peakRSSKilobytes ?? -1,
            "cache_stats": [
                "stdlib_resolution_hits": stats.stdlibResolutionHits,
                "stdlib_resolution_misses": stats.stdlibResolutionMisses,
                "ir_hits": stats.irModuleHits,
                "ir_misses": stats.irModuleMisses,
                "ir_chunk_hits": stats.irChunkHits,
                "ir_chunk_misses": stats.irChunkMisses,
                "ir_chunk_fallbacks": stats.irChunkFallbacks,
                "ir_chunk_skipped": stats.irChunkSkipped,
                "c_hits": stats.cArtifactHits,
                "c_misses": stats.cArtifactMisses,
                "stdlib_header_hits": stats.stdlibHeaderHits,
                "stdlib_header_misses": stats.stdlibHeaderMisses,
                "stdlib_decl_hits": stats.stdlibDeclHits,
                "stdlib_decl_misses": stats.stdlibDeclMisses,
                "type_hits": stats.typeSpecializationHits,
                "type_misses": stats.typeSpecializationMisses,
                "func_hits": stats.functionSpecializationHits,
                "func_misses": stats.functionSpecializationMisses,
                "skipped": stats.skippedSpecializations,
                "comptime_selector_hits": stats.comptimeSelectorHits,
                "comptime_selector_misses": stats.comptimeSelectorMisses,
                "comptime_pass_hits": stats.comptimePassHits,
                "comptime_pass_misses": stats.comptimePassMisses,
                "comptime_decl_hits": stats.comptimeDeclHits,
                "comptime_decl_misses": stats.comptimeDeclMisses,
                "bytecode_hits": stats.bytecodeHits,
                "bytecode_misses": stats.bytecodeMisses,
                "evictions": stats.evictions,
                "disk_hits": stats.diskHits,
                "disk_misses": stats.diskMisses,
                "disk_corrupt": stats.diskCorrupt,
                "disk_write_failures": stats.diskWriteFailures,
                "resolution_entries": stats.stdlibResolutionEntries,
                "ir_entries": stats.irModuleEntries,
                "ir_chunk_entries": stats.irChunkEntries,
                "c_entries": stats.cArtifactEntries,
                "comptime_selector_entries": stats.comptimeSelectorEntries,
                "comptime_pass_entries": stats.comptimePassEntries,
                "comptime_decl_entries": stats.comptimeDeclEntries,
                "bytecode_entries": stats.bytecodeEntries,
                "checked_program_hits": stats.checkedProgramHits,
                "checked_program_misses": stats.checkedProgramMisses,
                "checked_program_entries": stats.checkedProgramEntries,
                "parsed_file_hits": stats.parsedFileHits,
                "parsed_file_misses": stats.parsedFileMisses,
                "parsed_file_entries": stats.parsedFileEntries,
                "header_entries": stats.stdlibHeaderEntries,
                "decl_entries": stats.stdlibDeclEntries,
                "type_entries": stats.typeSpecializationEntries,
                "func_entries": stats.functionSpecializationEntries,
            ],
        ]
        if !profile.isEmpty {
            payload["profile"] = profile.map { entry in
                [
                    "phase": entry.phase.rawValue,
                    "calls": entry.calls,
                    "total_ms": entry.totalMilliseconds,
                    "mean_ms": entry.meanMilliseconds,
                ] as [String: Any]
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}
