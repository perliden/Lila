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
    private let isASCII: Bool
    /// UTF-8 indices matching `lineStartUTF8Offsets`, used to map `String.Index`
    /// values to line-relative byte offsets without scanning the whole source.
    private let lineStartUTF8Indices: [String.Index]
    /// Byte offsets of non-continuation UTF-8 lead bytes for non-ASCII sources.
    /// Column computation becomes a binary search instead of a per-span line scan.
    private let scalarStartUTF8Offsets: [Int]

    public init(source: String) {
        let utf8 = source.utf8
        let bytes = Array(utf8)
        self.utf8Bytes = bytes
        self.totalUTF8Length = bytes.count

        var starts: [Int] = [0]
        var startIndices: [String.Index] = [utf8.startIndex]
        var byteOffset = 0
        var index = utf8.startIndex
        while byteOffset < bytes.count {
            let b = bytes[byteOffset]
            if b == 0x0D { // '\r'
                let step = (byteOffset + 1 < bytes.count && bytes[byteOffset + 1] == 0x0A) ? 2 : 1
                byteOffset += step
                index = utf8.index(index, offsetBy: step)
                starts.append(byteOffset)
                startIndices.append(index)
            } else if b == 0x0A { // '\n'
                byteOffset += 1
                index = utf8.index(after: index)
                starts.append(byteOffset)
                startIndices.append(index)
            } else {
                byteOffset += 1
                index = utf8.index(after: index)
            }
        }
        self.lineStartUTF8Offsets = starts
        self.lineStartUTF8Indices = startIndices

        let ascii = bytes.allSatisfy { $0 < 0x80 }
        self.isASCII = ascii
        if ascii {
            self.scalarStartUTF8Offsets = []
        } else {
            var scalars: [Int] = []
            scalars.reserveCapacity(bytes.count / 2)
            for i in 0..<bytes.count where (bytes[i] & 0xC0) != 0x80 {
                scalars.append(i)
            }
            self.scalarStartUTF8Offsets = scalars
        }
    }

    private static func lowerBound(_ values: [Int], _ target: Int) -> Int {
        var lo = 0
        var hi = values.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if values[mid] < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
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
        let column: Int
        if isASCII {
            column = clamped - lineStart + 1
        } else {
            let first = Self.lowerBound(scalarStartUTF8Offsets, lineStart)
            let after = Self.lowerBound(scalarStartUTF8Offsets, clamped)
            column = after - first + 1
        }
        return SourcePosition(line: lo + 1, column: column, utf8Offset: clamped)
    }

    /// Maps a `String.Index` in `source` to a 0-based UTF-8 byte offset.
    /// Resolution is line-relative rather than scanning from the start of the source.
    public func utf8Offset(of index: String.Index, in source: String) -> Int {
        let utf8Index = index.samePosition(in: source.utf8) ?? source.utf8.endIndex
        var lo = 0
        var hi = lineStartUTF8Indices.count - 1
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            if lineStartUTF8Indices[mid] <= utf8Index {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let lineStartIndex = lineStartUTF8Indices[lo]
        let withinLine = source.utf8.distance(from: lineStartIndex, to: utf8Index)
        return min(totalUTF8Length, lineStartUTF8Offsets[lo] + withinLine)
    }

    /// Maps a `String.Index` in `source` to a 1-based `SourcePosition`.
    public func position(at index: String.Index, in source: String) -> SourcePosition {
        position(atUTF8Offset: utf8Offset(of: index, in: source))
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
