// SourceSpan.swift
//
// Source positions, spans, fast line/column index lookup (`SourceLineIndex`),
// and statement/declaration span side-tables (`SourceSpanTable`).

import Foundation

/// A 1-based line/column position with a 0-based UTF-8 byte offset in a source string.
public struct SourcePosition: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let line: Int
    public let column: Int
    public let utf8Offset: Int

    public init(line: Int, column: Int, utf8Offset: Int = 0) {
        self.line = line
        self.column = column
        self.utf8Offset = utf8Offset
    }

    public var description: String {
        "\(line):\(column)"
    }
}

/// A source code span with optional file path, 1-based start/end line and column,
/// UTF-8 byte offset, and byte length.
public struct SourceSpan: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let file: String?
    public let line: Int
    public let column: Int
    public let length: Int
    public let endLine: Int
    public let endColumn: Int
    public let utf8Offset: Int

    /// Creates a zero-length span at a single position.
    public init(
        file: String? = nil,
        line: Int,
        column: Int,
        utf8Offset: Int = 0
    ) {
        self.file = file
        self.line = line
        self.column = column
        self.length = 0
        self.endLine = line
        self.endColumn = column
        self.utf8Offset = max(0, utf8Offset)
    }

    public init(
        file: String? = nil,
        line: Int,
        column: Int,
        length: Int = 0,
        endLine: Int,
        endColumn: Int,
        utf8Offset: Int = 0
    ) {
        self.file = file
        self.line = line
        self.column = column
        self.length = max(0, length)
        self.endLine = endLine
        self.endColumn = endColumn
        self.utf8Offset = max(0, utf8Offset)
    }

    public var description: String {
        if let file {
            return "\(file):\(line):\(column)"
        }
        return "line \(line), column \(column)"
    }

    /// Returns a span covering `self` through `other` (preserving `self.file ?? other.file`).
    public func merged(with other: SourceSpan) -> SourceSpan {
        let startIsSelf: Bool
        if line != other.line {
            startIsSelf = line < other.line
        } else if column != other.column {
            startIsSelf = column < other.column
        } else {
            startIsSelf = utf8Offset <= other.utf8Offset
        }

        let endIsOther: Bool
        if endLine != other.endLine {
            endIsOther = other.endLine > endLine
        } else if endColumn != other.endColumn {
            endIsOther = other.endColumn > endColumn
        } else {
            endIsOther = (other.utf8Offset + other.length) >= (utf8Offset + length)
        }

        let start = startIsSelf ? self : other
        let end = endIsOther ? other : self
        let mergedStartOffset = start.utf8Offset
        let mergedEndOffset = max(mergedStartOffset, end.utf8Offset + end.length)

        return SourceSpan(
            file: file ?? other.file,
            line: start.line,
            column: start.column,
            length: mergedEndOffset - mergedStartOffset,
            endLine: end.endLine,
            endColumn: end.endColumn,
            utf8Offset: mergedStartOffset
        )
    }
}

/// Precomputed UTF-8 line-start offsets for O(log L) line/column lookups on a source string.
public struct SourceLineIndex: Sendable {
    /// 0-based UTF-8 byte offsets of the start of each 1-based line.
    public let lineStartUTF8Offsets: [Int]
    public let totalUTF8Length: Int
    private let utf8Bytes: [UInt8]

    public init(source: String) {
        let bytes = Array(source.utf8)
        self.utf8Bytes = bytes
        self.totalUTF8Length = bytes.count

        var starts: [Int] = [0]
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x0D { // '\r'
                if i + 1 < bytes.count && bytes[i + 1] == 0x0A { // "\r\n"
                    i += 2
                } else {
                    i += 1
                }
                starts.append(i)
            } else if b == 0x0A { // '\n'
                i += 1
                starts.append(i)
            } else {
                i += 1
            }
        }
        self.lineStartUTF8Offsets = starts
    }

    /// Maps a 0-based UTF-8 byte offset to a 1-based `SourcePosition`.
    public func position(atUTF8Offset rawOffset: Int) -> SourcePosition {
        let clamped = min(max(0, rawOffset), totalUTF8Length)

        // Binary search for the greatest lineStart <= clamped.
        var lo = 0
        var hi = lineStartUTF8Offsets.count - 1
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            if lineStartUTF8Offsets[mid] <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        let lineStart = lineStartUTF8Offsets[lo]
        // Count Unicode scalar / UTF-8 lead bytes on this line up to `clamped` for column.
        var column = 1
        var i = lineStart
        while i < clamped {
            let b = utf8Bytes[i]
            // UTF-8 continuation bytes are 10xxxxxx (0x80..0xBF); count leading bytes only.
            if (b & 0xC0) != 0x80 {
                column += 1
            }
            i += 1
        }
        return SourcePosition(line: lo + 1, column: column, utf8Offset: clamped)
    }

    /// Maps a `String.Index` in `source` to a 1-based `SourcePosition`.
    public func position(at index: String.Index, in source: String) -> SourcePosition {
        let utf8Index = index.samePosition(in: source.utf8) ?? source.utf8.endIndex
        let offset = source.utf8.distance(from: source.utf8.startIndex, to: utf8Index)
        return position(atUTF8Offset: offset)
    }

    /// Builds a `SourceSpan` between two `String.Index` positions in `source`.
    /// Reversed ranges (`end` before `start`) collapse to a zero-length span at `start`.
    public func span(
        from start: String.Index,
        to end: String.Index,
        in source: String,
        file: String? = nil
    ) -> SourceSpan {
        let startPos = position(at: start, in: source)
        let endPos = position(at: end, in: source)
        guard endPos.utf8Offset >= startPos.utf8Offset else {
            return SourceSpan(
                file: file,
                line: startPos.line,
                column: startPos.column,
                utf8Offset: startPos.utf8Offset
            )
        }
        return SourceSpan(
            file: file,
            line: startPos.line,
            column: startPos.column,
            length: endPos.utf8Offset - startPos.utf8Offset,
            endLine: endPos.line,
            endColumn: endPos.column,
            utf8Offset: startPos.utf8Offset
        )
    }
}

/// Side-table storing `SourceSpan` metadata for top-level statements and declarations
/// without bloating value-type `LilaStmt`/`LilaExpr` enum frames.
public struct SourceSpanTable: Equatable, Sendable {
    public static let empty = SourceSpanTable(file: nil)

    public let file: String?
    public var topLevelSpans: [Int: SourceSpan]
    public var declSpans: [String: SourceSpan]
    /// Parser-recorded per-statement flattened syntax occurrence lists keyed by
    /// the statement's exact source span.
    public var syntaxNodesByStatementSpan: [SourceSpan: [SyntaxSpanNode]]

    public init(
        file: String? = nil,
        topLevelSpans: [Int: SourceSpan] = [:],
        declSpans: [String: SourceSpan] = [:],
        syntaxNodesByStatementSpan: [SourceSpan: [SyntaxSpanNode]] = [:]
    ) {
        self.file = file
        self.topLevelSpans = topLevelSpans
        self.declSpans = declSpans
        self.syntaxNodesByStatementSpan = syntaxNodesByStatementSpan
    }

    public func span(forTopLevelStatementAt index: Int) -> SourceSpan? {
        topLevelSpans[index]
    }

    public func span(forDeclaration name: String) -> SourceSpan? {
        declSpans[name]
    }

    public func syntaxNodes(forStatementSpan span: SourceSpan) -> [SyntaxSpanNode]? {
        syntaxNodesByStatementSpan[span]
    }
}


/// Per-task/per-compilation side table mapping diagnostic values to the source
/// span at which they were produced. Enum diagnostics remain value types with
/// unchanged equality/case shape; reporters query the attached span via `.span`.
///
/// Each Swift task gets an isolated store keyed by its task identity, so two
/// concurrent compilations producing equal diagnostic values at different source
/// locations cannot overwrite each other. Stores are explicitly reset at the
/// start of each top-level compilation/execution turn to evict stale entries.
/// Safe as `@unchecked Sendable`: all registry and per-store mutable state is
/// guarded by locks.
final class LilaDiagnosticSpanStore: @unchecked Sendable {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var storesByTask: [UInt: LilaDiagnosticSpanStore] = [:]

        func store(for taskKey: UInt) -> LilaDiagnosticSpanStore {
            lock.lock()
            defer { lock.unlock() }
            if let existing = storesByTask[taskKey] { return existing }
            let store = LilaDiagnosticSpanStore()
            storesByTask[taskKey] = store
            return store
        }
    }

    private static let registry = Registry()

    /// Current task's isolated diagnostic span store.
    static var shared: LilaDiagnosticSpanStore {
        let key = withUnsafeCurrentTask { task -> UInt in
            guard let task else { return 0 }
            return UInt(bitPattern: task.hashValue)
        }
        return registry.store(for: key)
    }

    private let lock = NSLock()
    private var compileSpans: [String: SourceSpan] = [:]
    private var runtimeSpans: [String: SourceSpan] = [:]
    private var compileOrder: [String] = []
    private var runtimeOrder: [String] = []
    private let maxEntries = 2048

    private init() {}

    /// Evicts all entries in the current task's store at a compilation/run boundary.
    func reset() {
        lock.lock()
        compileSpans.removeAll(keepingCapacity: false)
        runtimeSpans.removeAll(keepingCapacity: false)
        compileOrder.removeAll(keepingCapacity: false)
        runtimeOrder.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func attach(_ span: SourceSpan, to error: LilaCompileError) {
        let key = String(reflecting: error)
        lock.lock()
        compileSpans[key] = span
        compileOrder.append(key)
        if compileOrder.count > maxEntries {
            let evicted = compileOrder.removeFirst()
            compileSpans.removeValue(forKey: evicted)
        }
        lock.unlock()
    }

    func attach(_ span: SourceSpan, to error: LilaRuntimeError) {
        let key = String(reflecting: error)
        lock.lock()
        runtimeSpans[key] = span
        runtimeOrder.append(key)
        if runtimeOrder.count > maxEntries {
            let evicted = runtimeOrder.removeFirst()
            runtimeSpans.removeValue(forKey: evicted)
        }
        lock.unlock()
    }

    func span(for error: LilaCompileError) -> SourceSpan? {
        let key = String(reflecting: error)
        lock.lock()
        defer { lock.unlock() }
        return compileSpans[key]
    }

    func span(for error: LilaRuntimeError) -> SourceSpan? {
        let key = String(reflecting: error)
        lock.lock()
        defer { lock.unlock() }
        return runtimeSpans[key]
    }

    /// Clears the current task's diagnostic span table.
    static func resetCurrentTask() {
        shared.reset()
    }
}
