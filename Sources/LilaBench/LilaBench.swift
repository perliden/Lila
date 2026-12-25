import Foundation
import LilaCompiler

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
}

struct BenchOptions {
    var corpus = "examples"
    var phase = BenchPhase.check
    var iterations = 3
    var warmup = 1
    var cacheEnabled = true
    var digest = false
    var json = false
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
        case "--help", "-h":
            print("""
            usage: lila-bench [--corpus examples|hot-generics] [--phase parse|resolve|check|ir|bytecode|c]
                              [--iterations N] [--warmup N] [--cache on|off] [--digest] [--json]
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
) throws -> (digest: String, warnings: Int) {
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
        let ir = try LilaIRLowerer.lowerProgram(checked.lowered)
        return (String(LilaStableHashCompat.hash(ir.dump())), checked.warnings.count)
    case .bytecode:
        let parsed = try parseFiles(unit.files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsed,
            requireEntryFile: true,
            buildMode: .debug
        )
        let ir = try LilaIRLowerer.lowerProgram(checked.lowered)
        let bc = LilaBytecodeCompiler.compile(ir, cacheKey: checked.lowered.cacheKey)
        return (String(LilaStableHashCompat.hash(bc.disassemble())), checked.warnings.count)
    case .c:
        let parsed = try parseFiles(unit.files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsed,
            requireEntryFile: true,
            buildMode: .debug
        )
        let ir = try LilaIRLowerer.lowerProgram(checked.lowered)
        let cSource = try LilaCBackend.emitC(from: ir, cacheKey: checked.lowered.cacheKey)
        return (String(LilaStableHashCompat.hash(cSource)), checked.warnings.count)
    }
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
}

private func durationMilliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000.0 + Double(duration.components.attoseconds) / 1e15
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

@main
struct LilaBench {
    static func main() {
        let options = parseOptions(Array(CommandLine.arguments.dropFirst()))
        let units: [BenchUnit]
        switch options.corpus {
        case "examples":
            units = exampleUnits()
        case "hot-generics":
            units = hotGenericUnits()
        default:
            fail("unknown corpus '\(options.corpus)'")
        }
        LilaCompilationCache.shared.setEnabled(options.cacheEnabled)
        if !options.cacheEnabled {
            LilaCompilationCache.shared.reset()
        }

        // Preflight each unit so outdated/broken examples are reported as skipped
        // instead of aborting the whole benchmark. With the cache enabled this
        // also warms the cache before timed iterations.
        var runnable: [BenchUnit] = []
        var skipped: [String] = []
        for unit in units {
            do {
                _ = try runPhase(options.phase, unit: unit)
                runnable.append(unit)
            } catch {
                skipped.append(unit.name)
                FileHandle.standardError.write(Data("lila-bench: skipping \(unit.name): \(error)\n".utf8))
            }
        }

        var digests: [String: String] = [:]
        var allWarnings = 0
        for _ in 0..<options.warmup {
            for unit in runnable {
                do {
                    let result = try runPhase(options.phase, unit: unit)
                    if options.digest { digests[unit.name] = result.digest }
                } catch {
                    fail("benchmark failed in \(unit.name): \(error)")
                }
            }
        }
        var samples: [Double] = []
        var totalMs = 0.0
        let clock = ContinuousClock()
        for _ in 0..<options.iterations {
            for unit in runnable {
                let start = clock.now
                let result: (digest: String, warnings: Int)
                do {
                    result = try runPhase(options.phase, unit: unit)
                } catch {
                    fail("benchmark failed in \(unit.name): \(error)")
                }
                let elapsed = durationMilliseconds(start.duration(to: clock.now))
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
            stats: stats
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
    let stats: LilaCompilationCache.Stats

    func humanString() -> String {
        let cache = cacheEnabled ? "on" : "off"
        return """
        corpus=\(corpus) phase=\(phase) cache=\(cache) units=\(units) skipped_units=\(skipped.count) iterations=\(iterations) samples=\(samples)
        total_ms=\(String(format: "%.2f", totalMs)) mean_ms=\(String(format: "%.2f", meanMs)) p50_ms=\(String(format: "%.2f", p50Ms)) p95_ms=\(String(format: "%.2f", p95Ms)) warnings=\(warnings)
        cache_stats stdlib_resolution_hits=\(stats.stdlibResolutionHits) stdlib_resolution_misses=\(stats.stdlibResolutionMisses) ir_hits=\(stats.irModuleHits) ir_misses=\(stats.irModuleMisses) ir_chunk_hits=\(stats.irChunkHits) ir_chunk_misses=\(stats.irChunkMisses) ir_chunk_fallbacks=\(stats.irChunkFallbacks) ir_chunk_skipped=\(stats.irChunkSkipped) c_hits=\(stats.cArtifactHits) c_misses=\(stats.cArtifactMisses) stdlib_header_hits=\(stats.stdlibHeaderHits) stdlib_header_misses=\(stats.stdlibHeaderMisses) stdlib_decl_hits=\(stats.stdlibDeclHits) stdlib_decl_misses=\(stats.stdlibDeclMisses) type_hits=\(stats.typeSpecializationHits) type_misses=\(stats.typeSpecializationMisses) func_hits=\(stats.functionSpecializationHits) func_misses=\(stats.functionSpecializationMisses) skipped=\(stats.skippedSpecializations) comptime_selector_hits=\(stats.comptimeSelectorHits) comptime_selector_misses=\(stats.comptimeSelectorMisses) comptime_pass_hits=\(stats.comptimePassHits) comptime_pass_misses=\(stats.comptimePassMisses) bytecode_hits=\(stats.bytecodeHits) bytecode_misses=\(stats.bytecodeMisses) evictions=\(stats.evictions) disk_hits=\(stats.diskHits) disk_misses=\(stats.diskMisses) disk_corrupt=\(stats.diskCorrupt) disk_write_failures=\(stats.diskWriteFailures) entries=(resolution:\(stats.stdlibResolutionEntries),ir:\(stats.irModuleEntries),ir_chunk:\(stats.irChunkEntries),c:\(stats.cArtifactEntries),header:\(stats.stdlibHeaderEntries),decl:\(stats.stdlibDeclEntries),type:\(stats.typeSpecializationEntries),func:\(stats.functionSpecializationEntries),comptimeSelector:\(stats.comptimeSelectorEntries),comptimePass:\(stats.comptimePassEntries),bytecode:\(stats.bytecodeEntries))
        """
    }

    func jsonString() -> String {
        let payload: [String: Any] = [
            "corpus": corpus,
            "phase": phase,
            "cache": cacheEnabled,
            "iterations": iterations,
            "units": units,
            "skipped_units": skipped,
            "samples": samples,
            "total_ms": totalMs,
            "mean_ms": meanMs,
            "p50_ms": p50Ms,
            "p95_ms": p95Ms,
            "warnings": warnings,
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
                "bytecode_entries": stats.bytecodeEntries,
                "header_entries": stats.stdlibHeaderEntries,
                "decl_entries": stats.stdlibDeclEntries,
                "type_entries": stats.typeSpecializationEntries,
                "func_entries": stats.functionSpecializationEntries,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}
