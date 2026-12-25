// LilaPerformanceProfiler.swift
//
// Opt-in phase timing for compiler optimization work. Disabled by default so
// normal compilations pay only a single flag check per instrumented phase.
// Enable with `LILA_PROFILE=1`/`LILA_TIMINGS=1`, CLI `--timings`, or
// `LilaBench --profile`.

import Foundation

/// Coarse compiler phases tracked by `LilaPerformanceProfiler`.
public enum LilaProfilePhase: String, CaseIterable, Sendable {
    case parse
    case lex
    case stdlibSnapshot
    case moduleOverlay
    case moduleResolve
    case resolvePrune
    case resolveSort
    case resolveSymbolIndex
    case stdlibHeaderApply
    case stdlibHeaderBuild
    case typeCheck
    case postAudit
    case comptimePass
    case loweredAST
    case loweredIdentity
    case chunkPlan
    case irLower
    case bytecodeCompile
    case cEmit
    case cacheDiskDecode
    case cacheDiskEncode
    case cacheDiskChecksum
    case cacheDiskWrite
    case cacheDiskRead
}

public struct LilaProfileEntry: Sendable, Equatable {
    public let phase: LilaProfilePhase
    public let calls: Int
    public let totalNanoseconds: UInt64

    public var totalMilliseconds: Double {
        Double(totalNanoseconds) / 1_000_000.0
    }

    public var meanMilliseconds: Double {
        calls == 0 ? 0 : totalMilliseconds / Double(calls)
    }
}

/// Safe as `@unchecked Sendable`: all mutable state is guarded by `lock`.
public final class LilaPerformanceProfiler: @unchecked Sendable {
    public static let shared = LilaPerformanceProfiler()

    private struct Counters {
        var calls: Int = 0
        var totalNanoseconds: UInt64 = 0
    }

    private let lock = NSLock()
    private var enabled: Bool
    private var dumpOnExit: Bool
    private var registeredExit = false
    private var counters: [LilaProfilePhase: Counters] = [:]

    private init() {
        let env = ProcessInfo.processInfo.environment
        let raw = env["LILA_PROFILE"] ?? env["LILA_TIMINGS"] ?? ""
        let envEnabled = raw == "1" || raw == "true" || raw == "yes"
        self.enabled = envEnabled
        self.dumpOnExit = envEnabled
        if envEnabled {
            registerExitHandler()
        }
    }

    public var isEnabled: Bool {
        lock.lock()
        let value = enabled
        lock.unlock()
        return value
    }

    public func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }

    public func enableDumpOnExit() {
        lock.lock()
        dumpOnExit = true
        let shouldRegister = !registeredExit
        registeredExit = true
        lock.unlock()
        if shouldRegister {
            atexit(lilaProfilerDumpAtExit)
        }
    }

    private func registerExitHandler() {
        lock.lock()
        registeredExit = true
        lock.unlock()
        atexit(lilaProfilerDumpAtExit)
    }

    public func reset() {
        lock.lock()
        counters.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    @inline(__always)
    public func record(_ phase: LilaProfilePhase, nanoseconds: UInt64) {
        guard isEnabled else { return }
        lock.lock()
        var entry = counters[phase] ?? Counters()
        entry.calls += 1
        entry.totalNanoseconds &+= nanoseconds
        counters[phase] = entry
        lock.unlock()
    }

    @inline(__always)
    public func measure<T>(_ phase: LilaProfilePhase, _ body: () throws -> T) rethrows -> T {
        guard isEnabled else { return try body() }
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let end = DispatchTime.now().uptimeNanoseconds
            record(phase, nanoseconds: end &- start)
        }
        return try body()
    }

    public func snapshot() -> [LilaProfileEntry] {
        lock.lock()
        let copy = counters
        lock.unlock()
        return LilaProfilePhase.allCases.compactMap { phase in
            guard let entry = copy[phase], entry.calls > 0 else { return nil }
            return LilaProfileEntry(
                phase: phase,
                calls: entry.calls,
                totalNanoseconds: entry.totalNanoseconds
            )
        }
    }

    func dumpAtExitIfNeeded() {
        lock.lock()
        let shouldDump = dumpOnExit
        lock.unlock()
        guard shouldDump else { return }
        let entries = snapshot()
        guard !entries.isEmpty else { return }
        FileHandle.standardError.write(Data((formatReport() + "\n").utf8))
    }

    public func formatReport() -> String {
        let entries = snapshot()
        guard !entries.isEmpty else { return "profile (no phases recorded)" }
        var lines = ["profile phases=\(entries.count)"]
        for entry in entries {
            lines.append(String(
                format: "  %@ calls=%d total_ms=%.3f mean_ms=%.3f",
                entry.phase.rawValue,
                entry.calls,
                entry.totalMilliseconds,
                entry.meanMilliseconds
            ))
        }
        return lines.joined(separator: "\n")
    }
}

private func lilaProfilerDumpAtExit() {
    LilaPerformanceProfiler.shared.dumpAtExitIfNeeded()
}
