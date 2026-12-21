// LilaStdlibIntrinsics.swift
//
// Runtime host abstraction and shared intrinsic implementations used by LilaVM
// across both runtime and compile-time execution modes.

import Foundation
import Dispatch
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Host environment callbacks and arguments injected into runtime execution.
///
/// Thread-safe (`@unchecked Sendable`): all stored properties are immutable
/// `let` bindings initialized in `init`, and every callback is `@Sendable`.
public final class LilaRuntimeHost: @unchecked Sendable {
    public typealias OutputHandler = @Sendable (String) -> Void
    public typealias ReadLineHandler = @Sendable () -> String?
    public typealias FlushHandler = @Sendable () -> Void

    public let output: OutputHandler
    public let errorOutput: OutputHandler
    public let readLineHandler: ReadLineHandler
    public let flushHandler: FlushHandler
    public let programArgs: [String]

    public init(
        output: @escaping OutputHandler = { text in Swift.print(text, terminator: "") },
        errorOutput: @escaping OutputHandler = { text in
            if let data = text.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        },
        readLineHandler: @escaping ReadLineHandler = { Swift.readLine(strippingNewline: true) },
        flushHandler: @escaping FlushHandler = {
            _ = fflush(nil)
        },
        programArgs: [String] = []
    ) {
        self.output = output
        self.errorOutput = errorOutput
        self.readLineHandler = readLineHandler
        self.flushHandler = flushHandler
        self.programArgs = programArgs
    }

    public static func standard(
        output: @escaping OutputHandler = { text in Swift.print(text, terminator: "") },
        programArgs: [String] = []
    ) -> LilaRuntimeHost {
        LilaRuntimeHost(output: output, programArgs: programArgs)
    }
}

/// Errors thrown cleanly when pure intrinsics trap (bounds checks, invalid code points, parse traps).
public enum LilaIntrinsicTrap: Error, Sendable {
    case trapped(String)
}

// MARK: - Typed Intrinsic Result Contracts

/// Structured error codes shared by `std.fs` and `std.env` intrinsics.
///
/// Raw values are the exact status tokens exposed in the Lila-level
/// `__Buffer<String>` ABI (decoded by `std.fs.decodeFsError`).
public enum LilaFsErrorCode: String, CaseIterable, Equatable, Hashable, Sendable {
    case notFound = "not_found"
    case permissionDenied = "permission_denied"
    case alreadyExists = "already_exists"
    case isDirectory = "is_dir"
    case notDirectory = "not_dir"
    case invalidUtf8 = "invalid_utf8"
    case ioFailure = "io_failure"
}

public struct LilaFsError: Equatable, Sendable {
    public let code: LilaFsErrorCode
    public let detail: String

    public init(code: LilaFsErrorCode, detail: String) {
        self.code = code
        self.detail = detail
    }
}

/// Result contract for all `__fs*` intrinsics that return a status envelope.
///
/// Canonical `__Buffer<String>` ABI (`bufferElements`):
/// - `.success` -> `["ok", ""]`
/// - `.text(s)` -> `["ok", s]`
/// - `.entries(xs)` -> `["ok", xs[0], xs[1], ...]`
/// - `.failure(e)` -> `[e.code.rawValue, e.detail]`
public enum LilaFsResult: Equatable, Sendable {
    case success
    case text(String)
    case entries([String])
    case failure(LilaFsError)

    public var bufferElements: [String] {
        switch self {
        case .success:
            return ["ok", ""]
        case .text(let text):
            return ["ok", text]
        case .entries(let items):
            return ["ok"] + items
        case .failure(let error):
            return [error.code.rawValue, error.detail]
        }
    }
}

/// Result contract for `__ioReadLine`.
/// Canonical buffer ABI: `["ok", line]` or `["eof", ""]`.
public enum LilaReadLineResult: Equatable, Sendable {
    case line(String)
    case endOfFile

    public var bufferElements: [String] {
        switch self {
        case .line(let line):
            return ["ok", line]
        case .endOfFile:
            return ["eof", ""]
        }
    }
}

/// Result contract for `__envGet`.
/// Canonical buffer ABI: `["ok", value]` or `["missing", ""]`.
public enum LilaEnvironmentGetResult: Equatable, Sendable {
    case value(String)
    case missing

    public var bufferElements: [String] {
        switch self {
        case .value(let value):
            return ["ok", value]
        case .missing:
            return ["missing", ""]
        }
    }
}

/// Result contract for `__envCwd`.
/// Canonical buffer ABI: `["ok", cwd]`.
public enum LilaCurrentDirectoryResult: Equatable, Sendable {
    case path(String)

    public var bufferElements: [String] {
        switch self {
        case .path(let path):
            return ["ok", path]
        }
    }
}

/// Result contract for `__envSetCwd`.
/// Canonical buffer ABI: `["ok", ""]` or `["err", message]`.
public enum LilaOperationResult: Equatable, Sendable {
    case success
    case failure(String)

    public var bufferElements: [String] {
        switch self {
        case .success:
            return ["ok", ""]
        case .failure(let message):
            return ["err", message]
        }
    }
}

/// Typed payload carried by `ScalarValue.stringBuffer` until the VM materializes
/// the canonical `__Buffer<String>` representation via `elements`.
public enum LilaStringBuffer: Equatable, Sendable {
    case readLine(LilaReadLineResult)
    case fileSystem(LilaFsResult)
    case environmentGet(LilaEnvironmentGetResult)
    case currentDirectory(LilaCurrentDirectoryResult)
    case operation(LilaOperationResult)
    case arguments([String])

    public var elements: [String] {
        switch self {
        case .readLine(let result):
            return result.bufferElements
        case .fileSystem(let result):
            return result.bufferElements
        case .environmentGet(let result):
            return result.bufferElements
        case .currentDirectory(let result):
            return result.bufferElements
        case .operation(let result):
            return result.bufferElements
        case .arguments(let items):
            return items
        }
    }
}

/// Shared cross-backend implementations of standard library intrinsics.
public enum LilaStdlibIntrinsics {
    /// Serializes process-global environment and working-directory mutations against
    /// reads and concurrent runtime thread execution.
    private static let processStateLock = NSLock()
    // MARK: - String Intrinsics (Unicode Scalar Semantics)

    public static func strLen(_ s: String) -> Int64 {
        Int64(s.unicodeScalars.count)
    }

    public static func strByteLen(_ s: String) -> Int64 {
        Int64(s.utf8.count)
    }

    public static func strValidateUtf8Range(_ s: String, start: Int64, end: Int64) throws {
        let utf8Count = s.utf8.count
        guard start >= 0 && end >= start && end <= Int64(utf8Count) else {
            throw LilaIntrinsicTrap.trapped(
                "StringSlice range \(start)..<\(end) out of bounds for string of byte length \(utf8Count)"
            )
        }
        func isScalarBoundary(_ byteOffset: Int) -> Bool {
            if byteOffset == 0 || byteOffset == utf8Count { return true }
            let idx = s.utf8.index(s.utf8.startIndex, offsetBy: byteOffset)
            return (s.utf8[idx] & 0xC0) != 0x80
        }
        guard isScalarBoundary(Int(start)) else {
            throw LilaIntrinsicTrap.trapped(
                "StringSlice start byte offset \(start) does not lie on a UTF-8 scalar boundary"
            )
        }
        guard isScalarBoundary(Int(end)) else {
            throw LilaIntrinsicTrap.trapped(
                "StringSlice end byte offset \(end) does not lie on a UTF-8 scalar boundary"
            )
        }
    }

    public static func strByteSlice(_ s: String, start: Int64, end: Int64) throws -> String {
        try strValidateUtf8Range(s, start: start, end: end)
        let startIdx = s.utf8.index(s.utf8.startIndex, offsetBy: Int(start))
        let endIdx = s.utf8.index(s.utf8.startIndex, offsetBy: Int(end))
        return String(decoding: s.utf8[startIdx..<endIdx], as: UTF8.self)
    }

    public static func strCharAt(_ s: String, index: Int64) throws -> String {
        let scalars = Array(s.unicodeScalars)
        guard index >= 0 && index < Int64(scalars.count) else {
            throw LilaIntrinsicTrap.trapped(
                "__strCharAt index \(index) out of bounds for string of length \(scalars.count)"
            )
        }
        return String(scalars[Int(index)])
    }

    public static func strSlice(_ s: String, start: Int64, end: Int64) throws -> String {
        let scalars = Array(s.unicodeScalars)
        guard start >= 0 && end >= start && end <= Int64(scalars.count) else {
            throw LilaIntrinsicTrap.trapped(
                "__strSlice range \(start)..<\(end) out of bounds for string of length \(scalars.count)"
            )
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars[Int(start)..<Int(end)])
        return String(out)
    }

    public static func strCodePointAt(_ s: String, index: Int64) throws -> Int64 {
        let scalars = Array(s.unicodeScalars)
        guard index >= 0 && index < Int64(scalars.count) else {
            throw LilaIntrinsicTrap.trapped(
                "__strCodePointAt index \(index) out of bounds for string of length \(scalars.count)"
            )
        }
        return Int64(scalars[Int(index)].value)
    }

    public static func strFromCodePoint(_ cp: Int64) throws -> String {
        guard cp >= 0 && cp <= 0x10FFFF,
              let scalar = Unicode.Scalar(UInt32(cp)) else {
            throw LilaIntrinsicTrap.trapped("invalid Unicode scalar code point: \(cp)")
        }
        return String(scalar)
    }

    private static func scalarsMatch(
        _ scalars: [Unicode.Scalar],
        _ needle: [Unicode.Scalar],
        at index: Int
    ) -> Bool {
        for offset in 0..<needle.count where scalars[index + offset] != needle[offset] {
            return false
        }
        return true
    }

    public static func strIndexOf(_ s: String, needle: String, start: Int64) -> Int64 {
        let scalars = Array(s.unicodeScalars)
        let needleScalars = Array(needle.unicodeScalars)
        let clampedStart = max(0, Int(clamping: start))
        if clampedStart > scalars.count {
            return -1
        }
        if needleScalars.isEmpty {
            return Int64(clampedStart)
        }
        if needleScalars.count > scalars.count - clampedStart {
            return -1
        }
        let limit = scalars.count - needleScalars.count
        for i in clampedStart...limit {
            if scalarsMatch(scalars, needleScalars, at: i) {
                return Int64(i)
            }
        }
        return -1
    }

    public static func strLastIndexOf(_ s: String, needle: String) -> Int64 {
        let scalars = Array(s.unicodeScalars)
        let needleScalars = Array(needle.unicodeScalars)
        if needleScalars.isEmpty {
            return Int64(scalars.count)
        }
        if needleScalars.count > scalars.count {
            return -1
        }
        for i in stride(from: scalars.count - needleScalars.count, through: 0, by: -1) {
            if scalarsMatch(scalars, needleScalars, at: i) {
                return Int64(i)
            }
        }
        return -1
    }

    public static func strToLower(_ s: String) -> String {
        s.lowercased()
    }

    public static func strToUpper(_ s: String) -> String {
        s.uppercased()
    }

    public static func strTrim(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func strTrimStart(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var i = 0
        while i < scalars.count && CharacterSet.whitespacesAndNewlines.contains(scalars[i]) {
            i += 1
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars[i...])
        return String(out)
    }

    public static func strTrimEnd(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var end = scalars.count
        while end > 0 && CharacterSet.whitespacesAndNewlines.contains(scalars[end - 1]) {
            end -= 1
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars[..<end])
        return String(out)
    }

    // MARK: - Numeric String Conversion Intrinsics

    public static func floatToString(_ x: Double) -> String {
        String(x)
    }

    private static func parseDouble(_ s: String) -> Double? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("0x") || lower.hasPrefix("+0x") || lower.hasPrefix("-0x") {
            return nil
        }
        if trimmed.contains("_") {
            return nil
        }
        return Double(trimmed)
    }

    public static func parseFloatValid(_ s: String) -> Bool {
        parseDouble(s) != nil
    }

    public static func parseFloatValue(_ s: String) throws -> Double {
        guard let v = parseDouble(s) else {
            throw LilaIntrinsicTrap.trapped("__parseFloatValue called on invalid float string '\(s)'")
        }
        return v
    }

    // MARK: - Math Intrinsics (Float64)

    public static func mathSqrt(_ x: Double) -> Double { Foundation.sqrt(x) }
    public static func mathCbrt(_ x: Double) -> Double { Foundation.cbrt(x) }
    public static func mathPow(_ b: Double, _ e: Double) -> Double { Foundation.pow(b, e) }
    public static func mathSin(_ x: Double) -> Double { Foundation.sin(x) }
    public static func mathCos(_ x: Double) -> Double { Foundation.cos(x) }
    public static func mathTan(_ x: Double) -> Double { Foundation.tan(x) }
    public static func mathAsin(_ x: Double) -> Double { Foundation.asin(x) }
    public static func mathAcos(_ x: Double) -> Double { Foundation.acos(x) }
    public static func mathAtan(_ x: Double) -> Double { Foundation.atan(x) }
    public static func mathAtan2(_ y: Double, _ x: Double) -> Double { Foundation.atan2(y, x) }
    public static func mathHypot(_ x: Double, _ y: Double) -> Double { Foundation.hypot(x, y) }
    public static func mathExp(_ x: Double) -> Double { Foundation.exp(x) }
    public static func mathLn(_ x: Double) -> Double { Foundation.log(x) }
    public static func mathLog10(_ x: Double) -> Double { Foundation.log10(x) }
    public static func mathLog2(_ x: Double) -> Double { Foundation.log2(x) }
    public static func mathFloor(_ x: Double) -> Double { Foundation.floor(x) }
    public static func mathCeil(_ x: Double) -> Double { Foundation.ceil(x) }
    public static func mathRound(_ x: Double) -> Double { x.rounded() }
    public static func mathTrunc(_ x: Double) -> Double { Foundation.trunc(x) }
    public static func mathFmod(_ a: Double, _ b: Double) -> Double { Foundation.fmod(a, b) }
    public static func mathIsNaN(_ x: Double) -> Bool { x.isNaN }
    public static func mathIsInfinite(_ x: Double) -> Bool { x.isInfinite }
    public static func mathIsFinite(_ x: Double) -> Bool { x.isFinite }

    // MARK: - Deterministic PRNG Intrinsics (SplitMix64)

    public static func rngNext(_ state: UInt64) -> UInt64 {
        state &+ 0x9E3779B97F4A7C15
    }

    public static func rngMix(_ state: UInt64) -> UInt64 {
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    public static func rngToUnitFloat(_ bits: UInt64) -> Double {
        Double(bits >> 11) * (1.0 / 9007199254740992.0)
    }

    // MARK: - Console I/O Intrinsics

    public static func ioReadLineResult(host: LilaRuntimeHost) -> LilaReadLineResult {
        if let line = host.readLineHandler() {
            return .line(line)
        }
        return .endOfFile
    }

    public static func ioReadLine(host: LilaRuntimeHost) -> [String] {
        ioReadLineResult(host: host).bufferElements
    }

    // MARK: - File System Intrinsics

    private static func classifyFsError(_ error: Error, fallbackDetail: String? = nil) -> LilaFsError {
        let nsErr = error as NSError
        func mapNSError(_ err: NSError) -> LilaFsErrorCode? {
            if err.domain == NSPOSIXErrorDomain {
                switch Int32(err.code) {
                case ENOENT: return .notFound
                case EACCES, EPERM: return .permissionDenied
                case EEXIST: return .alreadyExists
                case EISDIR: return .isDirectory
                case ENOTDIR: return .notDirectory
                default: return nil
                }
            }
            if err.domain == NSCocoaErrorDomain {
                switch err.code {
                case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                    return .notFound
                case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
                    return .permissionDenied
                case NSFileWriteFileExistsError:
                    return .alreadyExists
                case NSFileReadInapplicableStringEncodingError:
                    return .invalidUtf8
                default:
                    if let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError,
                       let mapped = mapNSError(underlying) {
                        return mapped
                    }
                }
            }
            return nil
        }
        return LilaFsError(
            code: mapNSError(nsErr) ?? .ioFailure,
            detail: fallbackDetail ?? error.localizedDescription
        )
    }

    private static func checkPathExists(_ path: String) -> (exists: Bool, isDir: Bool) {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return (exists, isDir.boolValue)
    }

    private static func requireExistingPath(_ path: String, expectDirectory: Bool) -> LilaFsError? {
        let (exists, isDir) = checkPathExists(path)
        guard exists else { return LilaFsError(code: .notFound, detail: path) }
        if expectDirectory && !isDir { return LilaFsError(code: .notDirectory, detail: path) }
        if !expectDirectory && isDir { return LilaFsError(code: .isDirectory, detail: path) }
        return nil
    }

    public static func fsReadTextResult(_ path: String) -> LilaFsResult {
        if let err = requireExistingPath(path, expectDirectory: false) { return .failure(err) }
        do {
            let text = try String(contentsOfFile: path, encoding: .utf8)
            return .text(text)
        } catch {
            let classified = classifyFsError(error, fallbackDetail: nil)
            if classified.code == .notFound || classified.code == .invalidUtf8 {
                return .failure(LilaFsError(code: classified.code, detail: path))
            }
            return .failure(classified)
        }
    }

    public static func fsReadText(_ path: String) -> [String] {
        fsReadTextResult(path).bufferElements
    }

    public static func fsWriteTextResult(_ path: String, _ contents: String) -> LilaFsResult {
        if fsIsDir(path) {
            return .failure(LilaFsError(code: .isDirectory, detail: path))
        }
        do {
            try contents.write(toFile: path, atomically: true, encoding: .utf8)
            return .success
        } catch {
            return .failure(classifyFsError(error, fallbackDetail: path))
        }
    }

    public static func fsWriteText(_ path: String, _ contents: String) -> [String] {
        fsWriteTextResult(path, contents).bufferElements
    }

    public static func fsAppendTextResult(_ path: String, _ contents: String) -> LilaFsResult {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            return fsWriteTextResult(path, contents)
        }
        if fsIsDir(path) {
            return .failure(LilaFsError(code: .isDirectory, detail: path))
        }
        guard let data = contents.data(using: .utf8) else {
            return .failure(LilaFsError(code: .invalidUtf8, detail: path))
        }
        do {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                try? handle.close()
                return .failure(classifyFsError(error))
            }
            do {
                try handle.close()
                return .success
            } catch {
                return .failure(classifyFsError(error))
            }
        } catch {
            return .failure(classifyFsError(error))
        }
    }

    public static func fsAppendText(_ path: String, _ contents: String) -> [String] {
        fsAppendTextResult(path, contents).bufferElements
    }

    public static func fsExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public static func fsIsFile(_ path: String) -> Bool {
        let (exists, isDir) = checkPathExists(path)
        return exists && !isDir
    }

    public static func fsIsDir(_ path: String) -> Bool {
        let (exists, isDir) = checkPathExists(path)
        return exists && isDir
    }

    public static func fsRemoveFileResult(_ path: String) -> LilaFsResult {
        if let err = requireExistingPath(path, expectDirectory: false) { return .failure(err) }
        do {
            try FileManager.default.removeItem(atPath: path)
            return .success
        } catch {
            return .failure(classifyFsError(error))
        }
    }

    public static func fsRemoveFile(_ path: String) -> [String] {
        fsRemoveFileResult(path).bufferElements
    }

    public static func fsRemoveDirResult(_ path: String) -> LilaFsResult {
        if let err = requireExistingPath(path, expectDirectory: true) { return .failure(err) }
        do {
            try FileManager.default.removeItem(atPath: path)
            return .success
        } catch {
            return .failure(classifyFsError(error))
        }
    }

    public static func fsRemoveDir(_ path: String) -> [String] {
        fsRemoveDirResult(path).bufferElements
    }

    public static func fsCreateDirAllResult(_ path: String) -> LilaFsResult {
        let (exists, isDir) = checkPathExists(path)
        if exists && !isDir {
            return .failure(LilaFsError(code: .notDirectory, detail: path))
        }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return .success
        } catch {
            return .failure(classifyFsError(error))
        }
    }

    public static func fsCreateDirAll(_ path: String) -> [String] {
        fsCreateDirAllResult(path).bufferElements
    }

    public static func fsListDirResult(_ path: String) -> LilaFsResult {
        if let err = requireExistingPath(path, expectDirectory: true) { return .failure(err) }
        do {
            let items = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
            return .entries(items)
        } catch {
            return .failure(classifyFsError(error))
        }
    }

    public static func fsListDir(_ path: String) -> [String] {
        fsListDirResult(path).bufferElements
    }

    // MARK: - Environment Intrinsics

    private static func isValidEnvironmentName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("=")
    }

    public static func envGetResult(_ name: String) -> LilaEnvironmentGetResult {
        processStateLock.lock()
        defer { processStateLock.unlock() }
        if let val = ProcessInfo.processInfo.environment[name] {
            return .value(val)
        }
        return .missing
    }

    public static func envGet(_ name: String) -> [String] {
        envGetResult(name).bufferElements
    }

    public static func envSet(_ name: String, _ value: String) -> Bool {
        guard isValidEnvironmentName(name) else { return false }
        processStateLock.lock()
        defer { processStateLock.unlock() }
        return setenv(name, value, 1) == 0
    }

    public static func envUnset(_ name: String) -> Bool {
        guard isValidEnvironmentName(name) else { return false }
        processStateLock.lock()
        defer { processStateLock.unlock() }
        return unsetenv(name) == 0
    }

    public static func envCwdResult() -> LilaCurrentDirectoryResult {
        processStateLock.lock()
        defer { processStateLock.unlock() }
        return .path(FileManager.default.currentDirectoryPath)
    }

    public static func envCwd() -> [String] {
        envCwdResult().bufferElements
    }

    public static func envSetCwdResult(_ path: String) -> LilaOperationResult {
        processStateLock.lock()
        defer { processStateLock.unlock() }
        if FileManager.default.changeCurrentDirectoryPath(path) {
            return .success
        }
        return .failure("failed to change directory to '\(path)'")
    }

    public static func envSetCwd(_ path: String) -> [String] {
        envSetCwdResult(path).bufferElements
    }

    // MARK: - Time & System Random Intrinsics

    public static func timeNowUnixNanos() -> Int64 {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return Int64(ts.tv_sec) &* 1_000_000_000 &+ Int64(ts.tv_nsec)
    }

    public static func timeMonotonicNanos() -> Int64 {
        let nanos = DispatchTime.now().uptimeNanoseconds
        return Int64(bitPattern: nanos)
    }

    public static func timeSleepMillis(_ ms: Int64) throws {
        if ms < 0 {
            throw LilaIntrinsicTrap.trapped("sleep duration cannot be negative (\(ms) ms)")
        }
        if ms > 0 {
            Thread.sleep(forTimeInterval: Double(ms) / 1000.0)
        }
    }

    public static func randUInt64() -> UInt64 {
        UInt64.random(in: UInt64.min...UInt64.max)
    }

    // MARK: - Unified Cross-Backend Dispatch

    public enum ScalarValue: Equatable, Sendable {
        case void
        case bool(Bool)
        case int64(Int64)
        case uint64(UInt64)
        case float64(Double)
        case string(String)
        case stringBuffer(LilaStringBuffer)
    }

    private static func expectString(_ args: [ScalarValue], _ idx: Int, _ name: String) throws -> String {
        guard idx < args.count, case .string(let s) = args[idx] else {
            throw LilaIntrinsicTrap.trapped("intrinsic '\(name)' expected String at argument \(idx)")
        }
        return s
    }

    private static func expectInt64(_ args: [ScalarValue], _ idx: Int, _ name: String) throws -> Int64 {
        guard idx < args.count, case .int64(let n) = args[idx] else {
            throw LilaIntrinsicTrap.trapped("intrinsic '\(name)' expected Int64 at argument \(idx)")
        }
        return n
    }

    private static func expectUInt64(_ args: [ScalarValue], _ idx: Int, _ name: String) throws -> UInt64 {
        guard idx < args.count, case .uint64(let u) = args[idx] else {
            throw LilaIntrinsicTrap.trapped("intrinsic '\(name)' expected UInt64 at argument \(idx)")
        }
        return u
    }

    private static func expectFloat64(_ args: [ScalarValue], _ idx: Int, _ name: String) throws -> Double {
        guard idx < args.count, case .float64(let d) = args[idx] else {
            throw LilaIntrinsicTrap.trapped("intrinsic '\(name)' expected Float64 at argument \(idx)")
        }
        return d
    }

    /// Evaluates pure scalar stdlib intrinsics selected by `IRIntrinsic`.
    /// Returns `nil` for non-scalar or effectful operations.
    public static func executePureScalarIntrinsic(
        _ op: IRIntrinsic,
        args: [ScalarValue]
    ) throws -> ScalarValue? {
        let name = op.rawValue
        switch op {
        // String intrinsics
        case .strLen:
            return .int64(strLen(try expectString(args, 0, name)))
        case .strByteLen:
            return .int64(strByteLen(try expectString(args, 0, name)))
        case .strCharAt:
            return .string(try strCharAt(try expectString(args, 0, name), index: try expectInt64(args, 1, name)))
        case .strSlice:
            return .string(try strSlice(try expectString(args, 0, name), start: try expectInt64(args, 1, name), end: try expectInt64(args, 2, name)))
        case .strValidateUtf8Range:
            try strValidateUtf8Range(try expectString(args, 0, name), start: try expectInt64(args, 1, name), end: try expectInt64(args, 2, name))
            return .void
        case .strByteSlice:
            return .string(try strByteSlice(try expectString(args, 0, name), start: try expectInt64(args, 1, name), end: try expectInt64(args, 2, name)))
        case .strCodePointAt:
            return .int64(try strCodePointAt(try expectString(args, 0, name), index: try expectInt64(args, 1, name)))
        case .strFromCodePoint:
            return .string(try strFromCodePoint(try expectInt64(args, 0, name)))
        case .strIndexOf:
            return .int64(strIndexOf(try expectString(args, 0, name), needle: try expectString(args, 1, name), start: try expectInt64(args, 2, name)))
        case .strLastIndexOf:
            return .int64(strLastIndexOf(try expectString(args, 0, name), needle: try expectString(args, 1, name)))
        case .strToLower:
            return .string(strToLower(try expectString(args, 0, name)))
        case .strToUpper:
            return .string(strToUpper(try expectString(args, 0, name)))
        case .strTrim:
            return .string(strTrim(try expectString(args, 0, name)))
        case .strTrimStart:
            return .string(strTrimStart(try expectString(args, 0, name)))
        case .strTrimEnd:
            return .string(strTrimEnd(try expectString(args, 0, name)))

        // Float conversion intrinsics
        case .floatToString:
            return .string(floatToString(try expectFloat64(args, 0, name)))
        case .parseFloatValid:
            return .bool(parseFloatValid(try expectString(args, 0, name)))
        case .parseFloatValue:
            return .float64(try parseFloatValue(try expectString(args, 0, name)))

        // Math intrinsics
        case .mathSqrt:
            return .float64(mathSqrt(try expectFloat64(args, 0, name)))
        case .mathCbrt:
            return .float64(mathCbrt(try expectFloat64(args, 0, name)))
        case .mathSin:
            return .float64(mathSin(try expectFloat64(args, 0, name)))
        case .mathCos:
            return .float64(mathCos(try expectFloat64(args, 0, name)))
        case .mathTan:
            return .float64(mathTan(try expectFloat64(args, 0, name)))
        case .mathAsin:
            return .float64(mathAsin(try expectFloat64(args, 0, name)))
        case .mathAcos:
            return .float64(mathAcos(try expectFloat64(args, 0, name)))
        case .mathAtan:
            return .float64(mathAtan(try expectFloat64(args, 0, name)))
        case .mathExp:
            return .float64(mathExp(try expectFloat64(args, 0, name)))
        case .mathLn:
            return .float64(mathLn(try expectFloat64(args, 0, name)))
        case .mathLog10:
            return .float64(mathLog10(try expectFloat64(args, 0, name)))
        case .mathLog2:
            return .float64(mathLog2(try expectFloat64(args, 0, name)))
        case .mathFloor:
            return .float64(mathFloor(try expectFloat64(args, 0, name)))
        case .mathCeil:
            return .float64(mathCeil(try expectFloat64(args, 0, name)))
        case .mathRound:
            return .float64(mathRound(try expectFloat64(args, 0, name)))
        case .mathTrunc:
            return .float64(mathTrunc(try expectFloat64(args, 0, name)))
        case .mathIsNaN:
            return .bool(mathIsNaN(try expectFloat64(args, 0, name)))
        case .mathIsInfinite:
            return .bool(mathIsInfinite(try expectFloat64(args, 0, name)))
        case .mathIsFinite:
            return .bool(mathIsFinite(try expectFloat64(args, 0, name)))
        case .mathPow:
            return .float64(mathPow(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        case .mathAtan2:
            return .float64(mathAtan2(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        case .mathHypot:
            return .float64(mathHypot(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        case .mathFmod:
            return .float64(mathFmod(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))

        // Deterministic PRNG intrinsics
        case .rngNext:
            return .uint64(rngNext(try expectUInt64(args, 0, name)))
        case .rngMix:
            return .uint64(rngMix(try expectUInt64(args, 0, name)))
        case .rngToUnitFloat:
            return .float64(rngToUnitFloat(try expectUInt64(args, 0, name)))

        // Non-scalar, effectful, and runtime-only intrinsics are not handled here.
        case .trap,
             .bufAlloc, .bufGet, .bufSet, .bufSetMut, .bufClear, .bufClearMut, .bufLen,
             .bufAt, .bufAtMut, .bufSwap, .bufResize, .bufTake,
             .bufShiftRight, .bufShiftLeft, .bufMutDup, .bufEmpty,
             .formatValue, .builtinCompare, .builtinHash,
             .executeInvocation, .spawnUnchecked, .joinThread,
             .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioReadLine, .ioFlush,
             .debugPrintln, .debugNoOp,
             .fsReadText, .fsWriteText, .fsAppendText, .fsExists, .fsIsFile, .fsIsDir,
             .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll, .fsListDir,
             .envGet, .envSet, .envUnset, .envArgs, .envCwd, .envSetCwd,
             .timeNowUnixNanos, .timeMonotonicNanos, .timeSleepMillis, .randUInt64,
             .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed, .channelMpscCloneSender:
            return nil
        }
    }

    /// Evaluates effectful scalar stdlib intrinsics selected by `IRIntrinsic`.
    /// Returns `nil` for pure, non-scalar, or unsupported runtime-only operations.
    public static func executeEffectfulScalarIntrinsic(
        _ op: IRIntrinsic,
        args: [ScalarValue],
        host: LilaRuntimeHost
    ) throws -> ScalarValue? {
        let name = op.rawValue
        switch op {
        // Console I/O
        case .ioWrite:
            host.output(try expectString(args, 0, name))
            return .void
        case .ioWriteLine:
            host.output(try expectString(args, 0, name) + "\n")
            return .void
        case .ioWriteErr:
            host.errorOutput(try expectString(args, 0, name))
            return .void
        case .ioWriteErrLine:
            host.errorOutput(try expectString(args, 0, name) + "\n")
            return .void
        case .ioReadLine:
            return .stringBuffer(.readLine(ioReadLineResult(host: host)))
        case .ioFlush:
            host.flushHandler()
            return .void

        // File system
        case .fsReadText:
            return .stringBuffer(.fileSystem(fsReadTextResult(try expectString(args, 0, name))))
        case .fsWriteText:
            return .stringBuffer(.fileSystem(fsWriteTextResult(
                try expectString(args, 0, name),
                try expectString(args, 1, name)
            )))
        case .fsAppendText:
            return .stringBuffer(.fileSystem(fsAppendTextResult(
                try expectString(args, 0, name),
                try expectString(args, 1, name)
            )))
        case .fsExists:
            return .bool(fsExists(try expectString(args, 0, name)))
        case .fsIsFile:
            return .bool(fsIsFile(try expectString(args, 0, name)))
        case .fsIsDir:
            return .bool(fsIsDir(try expectString(args, 0, name)))
        case .fsRemoveFile:
            return .stringBuffer(.fileSystem(fsRemoveFileResult(try expectString(args, 0, name))))
        case .fsRemoveDir:
            return .stringBuffer(.fileSystem(fsRemoveDirResult(try expectString(args, 0, name))))
        case .fsCreateDirAll:
            return .stringBuffer(.fileSystem(fsCreateDirAllResult(try expectString(args, 0, name))))
        case .fsListDir:
            return .stringBuffer(.fileSystem(fsListDirResult(try expectString(args, 0, name))))

        // Environment
        case .envGet:
            return .stringBuffer(.environmentGet(envGetResult(try expectString(args, 0, name))))
        case .envSet:
            return .bool(envSet(try expectString(args, 0, name), try expectString(args, 1, name)))
        case .envUnset:
            return .bool(envUnset(try expectString(args, 0, name)))
        case .envArgs:
            return .stringBuffer(.arguments(host.programArgs))
        case .envCwd:
            return .stringBuffer(.currentDirectory(envCwdResult()))
        case .envSetCwd:
            return .stringBuffer(.operation(envSetCwdResult(try expectString(args, 0, name))))

        // Time & system random
        case .timeNowUnixNanos:
            return .int64(timeNowUnixNanos())
        case .timeMonotonicNanos:
            return .int64(timeMonotonicNanos())
        case .timeSleepMillis:
            try timeSleepMillis(try expectInt64(args, 0, name))
            return .void
        case .randUInt64:
            return .uint64(randUInt64())

        // Non-scalar, pure, and VM-handled intrinsics are not handled here.
        case .trap,
             .bufAlloc, .bufGet, .bufSet, .bufSetMut, .bufClear, .bufClearMut, .bufLen,
             .bufAt, .bufAtMut, .bufSwap, .bufResize, .bufTake,
             .bufShiftRight, .bufShiftLeft, .bufMutDup, .bufEmpty,
             .formatValue, .builtinCompare, .builtinHash,
             .executeInvocation, .spawnUnchecked, .joinThread,
             .debugPrintln, .debugNoOp,
             .strLen, .strByteLen, .strCharAt, .strSlice,
             .strValidateUtf8Range, .strByteSlice, .strCodePointAt, .strFromCodePoint,
             .strIndexOf, .strLastIndexOf, .strToLower, .strToUpper,
             .strTrim, .strTrimStart, .strTrimEnd,
             .floatToString, .parseFloatValid, .parseFloatValue,
             .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan,
             .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
             .mathExp, .mathLn, .mathLog10, .mathLog2,
             .mathFloor, .mathCeil, .mathRound, .mathTrunc, .mathFmod,
             .mathIsNaN, .mathIsInfinite, .mathIsFinite,
             .rngNext, .rngMix, .rngToUnitFloat,
             .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed, .channelMpscCloneSender:
            return nil
        }
    }
}
