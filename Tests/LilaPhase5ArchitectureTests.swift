import XCTest
@testable import LilaCompiler

final class LilaPhase5ArchitectureTests: LilaTestCase {

    // MARK: - SourceLineIndex & SourceSpan

    func testSourceLineIndexAndSpanComputation() {
        let source = "fn main() -> Void {\r\n    let x := 1\n    return\r}"
        let index = SourceLineIndex(source: source)

        XCTAssertEqual(index.lineStartUTF8Offsets.count, 4)

        let p0 = index.position(at: source.startIndex, in: source)
        XCTAssertEqual(p0, SourcePosition(line: 1, column: 1, utf8Offset: 0))

        let letRange = source.range(of: "let x := 1")!
        let letSpan = index.span(from: letRange.lowerBound, to: letRange.upperBound, in: source, file: "app.lila")
        XCTAssertEqual(letSpan.file, "app.lila")
        XCTAssertEqual(letSpan.line, 2)
        XCTAssertEqual(letSpan.column, 5)
        XCTAssertEqual(letSpan.endLine, 2)
        XCTAssertEqual(letSpan.endColumn, 15)
        XCTAssertEqual(letSpan.length, 10)
        XCTAssertEqual(letSpan.description, "app.lila:2:5")

        let retRange = source.range(of: "return")!
        let retSpan = index.span(from: retRange.lowerBound, to: retRange.upperBound, in: source)
        XCTAssertEqual(retSpan.line, 3)
        XCTAssertEqual(retSpan.column, 5)
        XCTAssertEqual(retSpan.description, "line 3, column 5")

        let merged = letSpan.merged(with: retSpan)
        XCTAssertEqual(merged.file, "app.lila")
        XCTAssertEqual(merged.line, 2)
        XCTAssertEqual(merged.column, 5)
        XCTAssertEqual(merged.endLine, 3)
        XCTAssertEqual(merged.endColumn, 11)
    }

    func testSourceLineIndexUTF8Columns() {
        let source = "let msg := \"π≈3\"\nlet y := 2"
        let index = SourceLineIndex(source: source)
        let yRange = source.range(of: "let y")!
        let pos = index.position(at: yRange.lowerBound, in: source)
        XCTAssertEqual(pos.line, 2)
        XCTAssertEqual(pos.column, 1)

        let threeRange = source.range(of: "3")!
        let threePos = index.position(at: threeRange.lowerBound, in: source)
        XCTAssertEqual(threePos.line, 1)
        // `let msg := "π≈` is 14 scalar characters before `3`, so `3` is column 15.
        XCTAssertEqual(threePos.column, 15)
    }

    func testSourceSpanMultibyteColumnsAndReversedRangeCollapse() {
        let source = "let s := \"π≈\"\nnext"
        let index = SourceLineIndex(source: source)
        let lineRange = source.range(of: "let s := \"π≈\"")!
        let span = index.span(from: lineRange.lowerBound, to: lineRange.upperBound, in: source, file: "u.lila")
        XCTAssertEqual(span.file, "u.lila")
        XCTAssertEqual(span.line, 1)
        XCTAssertEqual(span.column, 1)
        XCTAssertEqual(span.endLine, 1)
        // 13 Unicode scalars on the line -> 1-based end column 14, while length stays UTF-8 bytes (16).
        XCTAssertEqual(span.endColumn, 14)
        XCTAssertEqual(span.length, 16)
        XCTAssertEqual(span.utf8Offset, 0)

        let reversedStart = source.range(of: "next")!.lowerBound
        let reversedEnd = source.range(of: "let")!.upperBound
        let reversed = index.span(from: reversedStart, to: reversedEnd, in: source, file: "rev.lila")
        let startPos = index.position(at: reversedStart, in: source)
        XCTAssertEqual(startPos, SourcePosition(line: 2, column: 1, utf8Offset: 17))
        XCTAssertEqual(reversed.file, "rev.lila")
        XCTAssertEqual(reversed.line, 2)
        XCTAssertEqual(reversed.column, 1)
        XCTAssertEqual(reversed.endLine, 2)
        XCTAssertEqual(reversed.endColumn, 1)
        XCTAssertEqual(reversed.length, 0)
        XCTAssertEqual(reversed.utf8Offset, 17)

        let lineRangeFirst = source.range(of: "let")!
        let sameLineReversed = index.span(
            from: lineRangeFirst.upperBound,
            to: lineRangeFirst.lowerBound,
            in: source
        )
        XCTAssertEqual(sameLineReversed.line, 1)
        XCTAssertEqual(sameLineReversed.column, 4)
        XCTAssertEqual(sameLineReversed.endLine, 1)
        XCTAssertEqual(sameLineReversed.endColumn, 4)
        XCTAssertEqual(sameLineReversed.length, 0)
        XCTAssertEqual(sameLineReversed.utf8Offset, 3)
    }

    // MARK: - LilaLexer & LilaTokenStream

    func testLexerTokensSpansAndStreamNavigation() throws {
        let source = """
        /// Doc comment
        let count: Int64 := 0x10_FF
        let ratio := 1.25e-2
        for i in 1..5 { /* nested /* ok */ */ }
        let s := "hi\\n"
        """
        let tokens = try LilaLexer.tokenize(source: source, fileName: "demo.lila")
        var stream = LilaTokenStream(tokens: tokens)

        XCTAssertFalse(stream.isAtEnd)
        let doc = stream.advance()
        XCTAssertEqual(doc.kind, .docComment("Doc comment"))
        XCTAssertEqual(doc.span.line, 1)
        XCTAssertEqual(doc.span.column, 1)

        stream.skipNewlines()
        XCTAssertEqual(stream.current.kind, .keyword("let"))
        let mark = stream.checkpoint()
        XCTAssertEqual(stream.advance().kind, .keyword("let"))
        XCTAssertEqual(stream.advance().kind, .identifier("count"))
        XCTAssertEqual(stream.advance().kind, .colon)
        XCTAssertEqual(stream.advance().kind, .identifier("Int64"))
        XCTAssertEqual(stream.advance().kind, .operatorSymbol(":="))
        XCTAssertEqual(stream.advance().kind, .intLiteral("0x10_FF"))

        stream.restore(mark)
        XCTAssertEqual(stream.current.kind, .keyword("let"))

        // Verify range `1..5` does not collapse into float `1.`
        let rangeTokens = tokens.filter {
            $0.kind == .intLiteral("1") || $0.kind == .operatorSymbol("..") || $0.kind == .intLiteral("5")
        }
        XCTAssertEqual(rangeTokens.map(\.kind), [.intLiteral("1"), .operatorSymbol(".."), .intLiteral("5")])

        // Verify float literal
        XCTAssertTrue(tokens.contains { $0.kind == .floatLiteral("1.25e-2") })
        // Verify string literal
        XCTAssertTrue(tokens.contains { $0.kind == .stringLiteral("hi\n") })
        // Verify EOF terminator
        XCTAssertEqual(tokens.last?.kind, .eof)
    }

    func testLexerReportsExactErrorSpans() {
        let badComment = "let x := 1\n/* unclosed"
        XCTAssertThrowsError(try LilaLexer.tokenize(source: badComment, fileName: "bad.lila")) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(err)")
            }
            XCTAssertEqual(parseErr.file, "bad.lila")
            XCTAssertEqual(parseErr.line, 2)
            XCTAssertEqual(parseErr.column, 1)
            XCTAssertEqual(parseErr.description, "bad.lila:2:1: unterminated block comment")
        }

        let badString = "let s := \"abc"
        XCTAssertThrowsError(try LilaLexer.tokenize(source: badString, fileName: "str.lila")) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(err)")
            }
            XCTAssertEqual(parseErr.file, "str.lila")
            XCTAssertEqual(parseErr.line, 1)
            XCTAssertEqual(parseErr.column, 10)
        }
    }

    func testLexerTokenizesEntireStandardLibrary() throws {
        guard let stdlibURL = LilaModuleLoader.locateStandardLibrary() else {
            return XCTFail("Expected LilaStandardLibrary directory to exist")
        }
        let files = LilaModuleLoader.discoverLilaFiles(in: stdlibURL)
        XCTAssertFalse(files.isEmpty)
        for fileURL in files {
            let src = try String(contentsOf: fileURL, encoding: .utf8)
            let tokens = try LilaLexer.tokenize(source: src, fileName: fileURL.path)
            XCTAssertEqual(tokens.last?.kind, .eof, "Missing EOF token for \(fileURL.path)")
        }
    }

    // MARK: - parseLilaWithSpans, ProgramSymbolIndex & Span Propagation

    func testParseWithSpansAndProgramSymbolIndexPropagation() throws {
        let moduleSource = """
        @strictness(moderate)
        module Math.Extra

        public let factor := 2
        public fn scale(x: Int64) -> Int64 {
            return x * factor
        }
        """
        let mainSource = """
        open Math.Extra

        fn main() -> Int64 {
            return scale(21)
        }
        """

        let modParsed = try parseLilaWithSpans(source: moduleSource, fileName: "Math/Extra.lila")
        let mainParsed = try parseLilaWithSpans(source: mainSource, fileName: "main.lila")

        XCTAssertEqual(modParsed.spans.span(forTopLevelStatementAt: 2)?.line, 4)
        XCTAssertEqual(modParsed.spans.span(forTopLevelStatementAt: 3)?.line, 5)
        XCTAssertEqual(mainParsed.spans.span(forTopLevelStatementAt: 1)?.line, 3)

        let files = [
            LilaParsedFile(name: "Math/Extra.lila", statements: modParsed.statements, filePath: "Math/Extra.lila", spans: modParsed.spans),
            LilaParsedFile(name: "main.lila", statements: mainParsed.statements, filePath: "main.lila", spans: mainParsed.spans),
        ]

        let resolved = try LilaModuleSystem.compileFiles(files)
        let index = resolved.symbolIndex

        XCTAssertEqual(index.span(forCanonical: "Math.Extra.factor")?.file, "Math/Extra.lila")
        XCTAssertEqual(index.span(forCanonical: "Math.Extra.factor")?.line, 4)
        XCTAssertEqual(index.span(forCanonical: "Math.Extra.scale")?.line, 5)
        XCTAssertEqual(index.span(forCanonical: "main")?.file, "main.lila")
        XCTAssertEqual(index.span(forCanonical: "main")?.line, 3)

        XCTAssertNotNil(index.declaration(forCanonical: "Math.Extra.scale"))
        XCTAssertEqual(index.sourceName(forCanonical: "Math.Extra.scale"), "scale")
        XCTAssertNotNil(index.moduleID(forCanonicalPrefix: "Math.Extra"))

        // Moderate missing-doc warning should carry the declaration's SourceSpan.
        let docWarning = resolved.warnings.first { $0.message.contains("Math.Extra.scale") }
        XCTAssertNotNil(docWarning)
        XCTAssertEqual(docWarning?.span?.file, "Math/Extra.lila")
        XCTAssertEqual(docWarning?.span?.line, 5)
        XCTAssertTrue(docWarning?.description.hasPrefix("Math/Extra.lila:5:") == true)
    }

    func testModularizedResolverPreservesWhereOpenReexportAndConstSort() async throws {
        let libSrc = """
        module Lib

        public let base := 10
        public let derived := addOne(base)

        @sideEffects(Pure)
        public fn addOne(x: Int64) -> Int64 {
            return x + step
        } where {
            let step := 1
        }
        """
        let mainSrc = """
        open Lib

        fn main() -> Int64 {
            return derived + base
        }
        """

        let runner = LilaRunner()
        let exitCode = try await runner.run(files: [
            LilaSourceFile(name: "Lib.lila", source: libSrc),
            LilaSourceFile(name: "main.lila", source: mainSrc),
        ])
        XCTAssertEqual(exitCode, 21)
    }
}
