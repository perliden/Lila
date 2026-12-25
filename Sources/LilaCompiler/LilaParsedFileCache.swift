// LilaParsedFileCache.swift
//
// Persistent/in-memory cache for successful parser results. Reusing parsed
// statements, source spans, and token streams avoids re-running the parser and
// span recorder for unchanged files in repeated in-process compilations and
// across fresh CLI processes (for sufficiently large files).

import Foundation

struct LilaCachedParseResult: Sendable {
    let statements: [LilaStmt]
    let spans: SourceSpanTable
    let tokens: [LilaToken]
}

struct LilaCachedParseEntry: Sendable {
    let source: String
    let result: LilaCachedParseResult
}

struct LilaCacheParsedFileDTO: Codable, Equatable, Hashable, Sendable {
    let statements: [LilaCacheLilaStmtDTO]
    let spansFile: String?
    let topLevelSpans: [Int: LilaCacheSourceSpanDTO]
    let declSpans: [String: LilaCacheSourceSpanDTO]
    let syntaxNodesByStatementSpan: [LilaCacheSourceSpanDTO: [LilaCacheSyntaxSpanNodeDTO]]
    let tokens: [LilaCacheLilaTokenDTO]
}

extension LilaCachedParseResult {
    func toCacheDTO() -> LilaCacheParsedFileDTO {
        LilaCacheParsedFileDTO(
            statements: statements.map { $0.toCacheDTO() },
            spansFile: spans.file,
            topLevelSpans: spans.topLevelSpans.mapValues { $0.toCacheDTO() },
            declSpans: spans.declSpans.mapValues { $0.toCacheDTO() },
            syntaxNodesByStatementSpan: Dictionary(
                uniqueKeysWithValues: spans.syntaxNodesByStatementSpan.map { span, nodes in
                    (span.toCacheDTO(), nodes.map { $0.toCacheDTO() })
                }
            ),
            tokens: tokens.map { $0.toCacheDTO() }
        )
    }
}

extension LilaCacheParsedFileDTO {
    func toModel() -> LilaCachedParseResult {
        let syntaxMap = Dictionary(
            uniqueKeysWithValues: syntaxNodesByStatementSpan.map { spanDTO, nodes in
                (spanDTO.toModel(), nodes.map { $0.toModel() })
            }
        )
        let spanTable = SourceSpanTable(
            file: spansFile,
            topLevelSpans: topLevelSpans.mapValues { $0.toModel() },
            declSpans: declSpans.mapValues { $0.toModel() },
            syntaxNodesByStatementSpan: syntaxMap
        )
        return LilaCachedParseResult(
            statements: statements.map { $0.toModel() },
            spans: spanTable,
            tokens: tokens.map { $0.toModel() }
        )
    }
}

enum LilaParsedFileCache {
    /// Files smaller than this skip disk round-trips; parsing them is cheaper
    /// than encoding/decoding a persisted DTO.
    private static let diskCacheThresholdBytes = 1024

    private static func memoryKey(source: String, fileName: String?) -> String {
        let hash = LilaStableHash.fnv1a64(source)
        return "\(fileName ?? "")\u{1F}\(source.utf8.count)\u{1F}\(LilaStableHash.hex(hash))"
    }

    private static func diskKey(source: String, fileName: String?) -> String {
        "parse|v1|\(fileName ?? "")|\(LilaStableHash.sha256Hex(source))"
    }

    static func lookup(source: String, fileName: String?) -> LilaCachedParseResult? {
        let cache = LilaCompilationCache.shared
        guard cache.isEnabled else { return nil }
        let key = memoryKey(source: source, fileName: fileName)
        if let cached = cache.lookupParsedFile(key: key, source: source) {
            return cached
        }
        guard source.utf8.count >= diskCacheThresholdBytes else { return nil }
        let diskKey = diskKey(source: source, fileName: fileName)
        guard let dto = cache.lookupParsedFileFromDisk(key: diskKey) else { return nil }
        let result = dto.toModel()
        cache.storeParsedFile(key: key, source: source, result: result)
        return result
    }

    static func store(source: String, fileName: String?, result: LilaCachedParseResult) {
        let cache = LilaCompilationCache.shared
        guard cache.isEnabled else { return }
        let key = memoryKey(source: source, fileName: fileName)
        cache.storeParsedFile(key: key, source: source, result: result)
        guard source.utf8.count >= diskCacheThresholdBytes else { return }
        let diskKey = diskKey(source: source, fileName: fileName)
        cache.storeParsedFileToDisk(key: diskKey, dto: result.toCacheDTO())
    }
}
