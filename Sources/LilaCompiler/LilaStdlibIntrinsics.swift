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

    public static func ioReadLine(host: LilaRuntimeHost) -> [String] {
        if let line = host.readLineHandler() {
            return ["ok", line]
        }
        return ["eof", ""]
    }

    // MARK: - File System Intrinsics

    private static func classifyFsError(_ error: Error, fallbackDetail: String? = nil) -> [String] {
        let nsErr = error as NSError
        func mapNSError(_ err: NSError) -> String? {
            if err.domain == NSPOSIXErrorDomain {
                switch Int32(err.code) {
                case ENOENT: return "not_found"
                case EACCES, EPERM: return "permission_denied"
                case EEXIST: return "already_exists"
                case EISDIR: return "is_dir"
                case ENOTDIR: return "not_dir"
                default: return nil
                }
            }
            if err.domain == NSCocoaErrorDomain {
                switch err.code {
                case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                    return "not_found"
                case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
                    return "permission_denied"
                case NSFileWriteFileExistsError:
                    return "already_exists"
                case NSFileReadInapplicableStringEncodingError:
                    return "invalid_utf8"
                default:
                    if let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError,
                       let mapped = mapNSError(underlying) {
                        return mapped
                    }
                }
            }
            return nil
        }
        let code = mapNSError(nsErr) ?? "io_failure"
        return [code, fallbackDetail ?? error.localizedDescription]
    }

    private static func checkPathExists(_ path: String) -> (exists: Bool, isDir: Bool) {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return (exists, isDir.boolValue)
    }

    private static func requireExistingPath(_ path: String, expectDirectory: Bool) -> [String]? {
        let (exists, isDir) = checkPathExists(path)
        guard exists else { return ["not_found", path] }
        if expectDirectory && !isDir { return ["not_dir", path] }
        if !expectDirectory && isDir { return ["is_dir", path] }
        return nil
    }

    public static func fsReadText(_ path: String) -> [String] {
        if let err = requireExistingPath(path, expectDirectory: false) { return err }
        do {
            let text = try String(contentsOfFile: path, encoding: .utf8)
            return ["ok", text]
        } catch {
            let classified = classifyFsError(error, fallbackDetail: nil)
            if classified[0] == "not_found" || classified[0] == "invalid_utf8" {
                return [classified[0], path]
            }
            return classified
        }
    }

    public static func fsWriteText(_ path: String, _ contents: String) -> [String] {
        if fsIsDir(path) {
            return ["is_dir", path]
        }
        do {
            try contents.write(toFile: path, atomically: true, encoding: .utf8)
            return ["ok", ""]
        } catch {
            return classifyFsError(error, fallbackDetail: path)
        }
    }

    public static func fsAppendText(_ path: String, _ contents: String) -> [String] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            return fsWriteText(path, contents)
        }
        if fsIsDir(path) {
            return ["is_dir", path]
        }
        guard let data = contents.data(using: .utf8) else {
            return ["invalid_utf8", path]
        }
        do {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                try? handle.close()
                return classifyFsError(error)
            }
            do {
                try handle.close()
                return ["ok", ""]
            } catch {
                return classifyFsError(error)
            }
        } catch {
            return classifyFsError(error)
        }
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

    public static func fsRemoveFile(_ path: String) -> [String] {
        if let err = requireExistingPath(path, expectDirectory: false) { return err }
        do {
            try FileManager.default.removeItem(atPath: path)
            return ["ok", ""]
        } catch {
            return classifyFsError(error)
        }
    }

    public static func fsRemoveDir(_ path: String) -> [String] {
        if let err = requireExistingPath(path, expectDirectory: true) { return err }
        do {
            try FileManager.default.removeItem(atPath: path)
            return ["ok", ""]
        } catch {
            return classifyFsError(error)
        }
    }

    public static func fsCreateDirAll(_ path: String) -> [String] {
        let (exists, isDir) = checkPathExists(path)
        if exists && !isDir {
            return ["not_dir", path]
        }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return ["ok", ""]
        } catch {
            return classifyFsError(error)
        }
    }

    public static func fsListDir(_ path: String) -> [String] {
        if let err = requireExistingPath(path, expectDirectory: true) { return err }
        do {
            let items = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
            var out = ["ok"]
            out.append(contentsOf: items)
            return out
        } catch {
            return classifyFsError(error)
        }
    }

    // MARK: - Environment Intrinsics

    private static func isValidEnvironmentName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("=")
    }

    public static func envGet(_ name: String) -> [String] {
        processStateLock.lock()
        defer { processStateLock.unlock() }
        if let val = ProcessInfo.processInfo.environment[name] {
            return ["ok", val]
        }
        return ["missing", ""]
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

    public static func envCwd() -> [String] {
        processStateLock.lock()
        defer { processStateLock.unlock() }
        return ["ok", FileManager.default.currentDirectoryPath]
    }

    public static func envSetCwd(_ path: String) -> [String] {
        processStateLock.lock()
        defer { processStateLock.unlock() }
        if FileManager.default.changeCurrentDirectoryPath(path) {
            return ["ok", ""]
        }
        return ["err", "failed to change directory to '\(path)'"]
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

    public enum ScalarValue: Sendable {
        case void
        case bool(Bool)
        case int64(Int64)
        case uint64(UInt64)
        case float64(Double)
        case string(String)
        case stringBuffer([String])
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

    /// Evaluates pure scalar stdlib intrinsics; returns `nil` if `name` is not a pure scalar intrinsic.
    public static func executePureScalarIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        if let result = try executePureStringIntrinsic(name: name, args: args) { return result }
        if let result = try executePureFloatConversionIntrinsic(name: name, args: args) { return result }
        if let result = try executePureUnaryMathIntrinsic(name: name, args: args) { return result }
        if let result = try executePureBinaryMathIntrinsic(name: name, args: args) { return result }
        return try executePureRngIntrinsic(name: name, args: args)
    }

    private static func executePureStringIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__strLen":
            return .int64(strLen(try expectString(args, 0, name)))
        case "__strByteLen":
            return .int64(strByteLen(try expectString(args, 0, name)))
        case "__strCharAt":
            return .string(try strCharAt(try expectString(args, 0, name), index: try expectInt64(args, 1, name)))
        case "__strSlice":
            return .string(try strSlice(try expectString(args, 0, name), start: try expectInt64(args, 1, name), end: try expectInt64(args, 2, name)))
        case "__strValidateUtf8Range":
            try strValidateUtf8Range(try expectString(args, 0, name), start: try expectInt64(args, 1, name), end: try expectInt64(args, 2, name))
            return .void
        case "__strByteSlice":
            return .string(try strByteSlice(try expectString(args, 0, name), start: try expectInt64(args, 1, name), end: try expectInt64(args, 2, name)))
        case "__strCodePointAt":
            return .int64(try strCodePointAt(try expectString(args, 0, name), index: try expectInt64(args, 1, name)))
        case "__strFromCodePoint":
            return .string(try strFromCodePoint(try expectInt64(args, 0, name)))
        case "__strIndexOf":
            return .int64(strIndexOf(try expectString(args, 0, name), needle: try expectString(args, 1, name), start: try expectInt64(args, 2, name)))
        case "__strLastIndexOf":
            return .int64(strLastIndexOf(try expectString(args, 0, name), needle: try expectString(args, 1, name)))
        case "__strToLower":
            return .string(strToLower(try expectString(args, 0, name)))
        case "__strToUpper":
            return .string(strToUpper(try expectString(args, 0, name)))
        case "__strTrim":
            return .string(strTrim(try expectString(args, 0, name)))
        case "__strTrimStart":
            return .string(strTrimStart(try expectString(args, 0, name)))
        case "__strTrimEnd":
            return .string(strTrimEnd(try expectString(args, 0, name)))
        default:
            return nil
        }
    }

    private static func executePureFloatConversionIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__floatToString":
            return .string(floatToString(try expectFloat64(args, 0, name)))
        case "__parseFloatValid":
            return .bool(parseFloatValid(try expectString(args, 0, name)))
        case "__parseFloatValue":
            return .float64(try parseFloatValue(try expectString(args, 0, name)))
        default:
            return nil
        }
    }

    private static func executePureUnaryMathIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__mathSqrt":
            return .float64(mathSqrt(try expectFloat64(args, 0, name)))
        case "__mathCbrt":
            return .float64(mathCbrt(try expectFloat64(args, 0, name)))
        case "__mathSin":
            return .float64(mathSin(try expectFloat64(args, 0, name)))
        case "__mathCos":
            return .float64(mathCos(try expectFloat64(args, 0, name)))
        case "__mathTan":
            return .float64(mathTan(try expectFloat64(args, 0, name)))
        case "__mathAsin":
            return .float64(mathAsin(try expectFloat64(args, 0, name)))
        case "__mathAcos":
            return .float64(mathAcos(try expectFloat64(args, 0, name)))
        case "__mathAtan":
            return .float64(mathAtan(try expectFloat64(args, 0, name)))
        case "__mathExp":
            return .float64(mathExp(try expectFloat64(args, 0, name)))
        case "__mathLn":
            return .float64(mathLn(try expectFloat64(args, 0, name)))
        case "__mathLog10":
            return .float64(mathLog10(try expectFloat64(args, 0, name)))
        case "__mathLog2":
            return .float64(mathLog2(try expectFloat64(args, 0, name)))
        case "__mathFloor":
            return .float64(mathFloor(try expectFloat64(args, 0, name)))
        case "__mathCeil":
            return .float64(mathCeil(try expectFloat64(args, 0, name)))
        case "__mathRound":
            return .float64(mathRound(try expectFloat64(args, 0, name)))
        case "__mathTrunc":
            return .float64(mathTrunc(try expectFloat64(args, 0, name)))
        case "__mathIsNaN":
            return .bool(mathIsNaN(try expectFloat64(args, 0, name)))
        case "__mathIsInfinite":
            return .bool(mathIsInfinite(try expectFloat64(args, 0, name)))
        case "__mathIsFinite":
            return .bool(mathIsFinite(try expectFloat64(args, 0, name)))
        default:
            return nil
        }
    }

    private static func executePureBinaryMathIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__mathPow":
            return .float64(mathPow(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        case "__mathAtan2":
            return .float64(mathAtan2(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        case "__mathHypot":
            return .float64(mathHypot(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        case "__mathFmod":
            return .float64(mathFmod(try expectFloat64(args, 0, name), try expectFloat64(args, 1, name)))
        default:
            return nil
        }
    }

    private static func executePureRngIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__rngNext":
            return .uint64(rngNext(try expectUInt64(args, 0, name)))
        case "__rngMix":
            return .uint64(rngMix(try expectUInt64(args, 0, name)))
        case "__rngToUnitFloat":
            return .float64(rngToUnitFloat(try expectUInt64(args, 0, name)))
        default:
            return nil
        }
    }

    /// Evaluates effectful scalar stdlib intrinsics; returns `nil` if `name` is not recognized.
    public static func executeEffectfulScalarIntrinsic(
        name: String,
        args: [ScalarValue],
        host: LilaRuntimeHost
    ) throws -> ScalarValue? {
        if let result = try executeEffectfulConsoleIntrinsic(name: name, args: args, host: host) { return result }
        if let result = try executeEffectfulFileSystemIntrinsic(name: name, args: args) { return result }
        if let result = try executeEffectfulEnvironmentIntrinsic(name: name, args: args, host: host) { return result }
        return try executeEffectfulTimeAndRandomIntrinsic(name: name, args: args)
    }

    private static func executeEffectfulConsoleIntrinsic(
        name: String,
        args: [ScalarValue],
        host: LilaRuntimeHost
    ) throws -> ScalarValue? {
        switch name {
        case "__ioWrite":
            host.output(try expectString(args, 0, name))
            return .void
        case "__ioWriteLine":
            host.output(try expectString(args, 0, name) + "\n")
            return .void
        case "__ioWriteErr":
            host.errorOutput(try expectString(args, 0, name))
            return .void
        case "__ioWriteErrLine":
            host.errorOutput(try expectString(args, 0, name) + "\n")
            return .void
        case "__ioReadLine":
            return .stringBuffer(ioReadLine(host: host))
        case "__ioFlush":
            host.flushHandler()
            return .void
        default:
            return nil
        }
    }

    private static func executeEffectfulFileSystemIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__fsReadText":
            return .stringBuffer(fsReadText(try expectString(args, 0, name)))
        case "__fsWriteText":
            return .stringBuffer(fsWriteText(try expectString(args, 0, name), try expectString(args, 1, name)))
        case "__fsAppendText":
            return .stringBuffer(fsAppendText(try expectString(args, 0, name), try expectString(args, 1, name)))
        case "__fsExists":
            return .bool(fsExists(try expectString(args, 0, name)))
        case "__fsIsFile":
            return .bool(fsIsFile(try expectString(args, 0, name)))
        case "__fsIsDir":
            return .bool(fsIsDir(try expectString(args, 0, name)))
        case "__fsRemoveFile":
            return .stringBuffer(fsRemoveFile(try expectString(args, 0, name)))
        case "__fsRemoveDir":
            return .stringBuffer(fsRemoveDir(try expectString(args, 0, name)))
        case "__fsCreateDirAll":
            return .stringBuffer(fsCreateDirAll(try expectString(args, 0, name)))
        case "__fsListDir":
            return .stringBuffer(fsListDir(try expectString(args, 0, name)))
        default:
            return nil
        }
    }

    private static func executeEffectfulEnvironmentIntrinsic(
        name: String,
        args: [ScalarValue],
        host: LilaRuntimeHost
    ) throws -> ScalarValue? {
        switch name {
        case "__envGet":
            return .stringBuffer(envGet(try expectString(args, 0, name)))
        case "__envSet":
            return .bool(envSet(try expectString(args, 0, name), try expectString(args, 1, name)))
        case "__envUnset":
            return .bool(envUnset(try expectString(args, 0, name)))
        case "__envArgs":
            return .stringBuffer(host.programArgs)
        case "__envCwd":
            return .stringBuffer(envCwd())
        case "__envSetCwd":
            return .stringBuffer(envSetCwd(try expectString(args, 0, name)))
        default:
            return nil
        }
    }

    private static func executeEffectfulTimeAndRandomIntrinsic(name: String, args: [ScalarValue]) throws -> ScalarValue? {
        switch name {
        case "__timeNowUnixNanos":
            return .int64(timeNowUnixNanos())
        case "__timeMonotonicNanos":
            return .int64(timeMonotonicNanos())
        case "__timeSleepMillis":
            try timeSleepMillis(try expectInt64(args, 0, name))
            return .void
        case "__randUInt64":
            return .uint64(randUInt64())
        default:
            return nil
        }
    }
}
