import XCTest
@testable import LilaCompiler

final class LilaParserRegressionTests: LilaTestCase {

    // MARK: - TypeAnnotation.isFunctionTypeAfterParen

    private func parseTypeAnnotation(_ text: String) throws -> LilaType {
        var input = text[...]
        let type = try TypeAnnotation().parse(&input)
        XCTAssertTrue(input.isEmpty, "Unconsumed trailing input: \(input)")
        return type
    }

    func testFunctionTypeParenScanSkipsCommentsAndStringContents() throws {
        let expectedSimple = LilaType.pointer(
            .local(isMutable: false),
            .erasedClosure(
                params: [LilaFunctionParam(type: .int32, isTake: false)],
                returnType: .int32,
                effects: .unannotatedDefault
            )
        )

        XCTAssertEqual(try parseTypeAnnotation("view (/* ) */ Int32) -> Int32"), expectedSimple)
        XCTAssertEqual(
            try parseTypeAnnotation("view (\n// ) comment\nInt32\n) -> Int32"),
            expectedSimple
        )
        XCTAssertEqual(
            try parseTypeAnnotation("view (/* outer /* ) */ still */ Int32) -> Int32"),
            expectedSimple
        )

        let expectedPlainPtr = LilaType.pointer(
            .local(isMutable: false),
            .function(
                paramTypes: [.int32],
                returnType: .int32,
                effects: .unannotatedDefault
            )
        )
        XCTAssertEqual(try parseTypeAnnotation("view ((Int32) -> Int32)"), expectedPlainPtr)

        let boxedSimple = LilaType.pointer(
            .local(isMutable: false),
            .erasedClosure(
                params: [LilaFunctionParam(type: .generic(name: "Box", args: [.constant(.string("a)b"))]), isTake: false)],
                returnType: .int32,
                effects: .unannotatedDefault
            )
        )
        XCTAssertEqual(try parseTypeAnnotation(#"view (Box<"a)b">) -> Int32"#), boxedSimple)

        let boxedEscaped = LilaType.pointer(
            .local(isMutable: false),
            .erasedClosure(
                params: [LilaFunctionParam(type: .generic(name: "Box", args: [.constant(.string("a\")b"))]), isTake: false)],
                returnType: .int32,
                effects: .unannotatedDefault
            )
        )
        XCTAssertEqual(try parseTypeAnnotation(#"view (Box<"a\")b">) -> Int32"#), boxedEscaped)

        let parsed = try parseLila(
            source: "fn apply(f: view (/* ) */ Int32) -> Int32) -> Int32 { return f(1) }"
        )
        guard case .funcDecl(_, _, _, _, _, let params, let returnType, _, _, _) = parsed.first else {
            return XCTFail("Expected funcDecl")
        }
        XCTAssertEqual(params.count, 1)
        XCTAssertEqual(params.first?.type, expectedSimple)
        XCTAssertEqual(returnType, .int32)
    }

    // MARK: - isInlineBracedModuleHeader newline policy

    func testInlineBracedModuleHeaderRequiresSameLineModule() throws {
        let rejectionMessage = "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"
        for source in [
            "@strictness(moderate) public\nmodule m { public fn f() -> Int32 = 1 }",
            "@strictness(moderate) public /*\n*/ module m { public fn f() -> Int32 = 1 }",
        ] {
            XCTAssertThrowsError(try parseLila(source: source), "Expected rejection for:\n\(source)") { err in
                guard let typedErr = err as? LilaCompileError,
                      case .strictnessNotAllowed(let message) = typedErr.kind else {
                    return XCTFail("Expected strictnessNotAllowed, got \(err)")
                }
                XCTAssertEqual(message, rejectionMessage)
            }
        }

        let inline = try parseLila(
            source: "@strictness(moderate) public /* ok */ module m { public fn f() -> Int32 = 1 }"
        )
        guard case .moduleDecl(let visibility, let path, _, let strictness) = inline.first else {
            return XCTFail("Expected moduleDecl")
        }
        XCTAssertEqual(visibility, .public)
        XCTAssertEqual(path, ["m"])
        XCTAssertEqual(strictness, .moderate)

        let inlineAcrossLineAfterDirective = try parseLila(
            source: "@strictness(moderate)\npublic module m { public fn f() -> Int32 = 1 }"
        )
        guard case .moduleDecl(let visibility2, _, _, let strictness2) = inlineAcrossLineAfterDirective.first else {
            return XCTFail("Expected moduleDecl")
        }
        XCTAssertEqual(visibility2, .public)
        XCTAssertEqual(strictness2, .moderate)

        let braceless = try parseLila(
            source: "@strictness(moderate)\npublic module m\npublic fn f() -> Int32 = 1"
        )
        XCTAssertEqual(braceless.count, 3)
        guard case .strictnessDirective(let level) = braceless[0] else {
            return XCTFail("Expected strictnessDirective")
        }
        XCTAssertEqual(level, .moderate)
        guard case .moduleHeader(let visibility3, let path3) = braceless[1] else {
            return XCTFail("Expected moduleHeader")
        }
        XCTAssertEqual(visibility3, .public)
        XCTAssertEqual(path3, ["m"])
    }

    // MARK: - Open-ended bracket-range sentinel

    func testNestedOpenEndedBracketSlicesAreNotMisattributed() throws {
        let parsed = try parseLila(source: """
        let a := arr[other[1..]]
        let b := arr[other[..]]
        let c := arr[0[1..]]
        let d := arr[1..]
        """)

        XCTAssertEqual(parsed, [
            .letDecl(
                name: "a",
                type: nil,
                value: .subscriptAccess(
                    target: .variable("arr"),
                    index: .rangeSlice(
                        target: .variable("other"),
                        start: .intLiteral("1"),
                        end: nil,
                        isInclusive: true
                    )
                )
            ),
            .letDecl(
                name: "b",
                type: nil,
                value: .subscriptAccess(
                    target: .variable("arr"),
                    index: .rangeSlice(
                        target: .variable("other"),
                        start: nil,
                        end: nil,
                        isInclusive: true
                    )
                )
            ),
            .letDecl(
                name: "c",
                type: nil,
                value: .subscriptAccess(
                    target: .variable("arr"),
                    index: .rangeSlice(
                        target: .intLiteral("0"),
                        start: .intLiteral("1"),
                        end: nil,
                        isInclusive: true
                    )
                )
            ),
            .letDecl(
                name: "d",
                type: nil,
                value: .rangeSlice(
                    target: .variable("arr"),
                    start: .intLiteral("1"),
                    end: nil,
                    isInclusive: true
                )
            ),
        ])
    }

    // MARK: - Doc-comment normalization

    private func firstDocCommentToken(in tokens: [LilaToken]) -> String? {
        for token in tokens {
            if case .docComment(let body) = token.kind {
                return body
            }
        }
        return nil
    }

    func testDocCommentNormalizationIsSharedBetweenLexerAndParser() throws {
        let lineSource = "///  Indented doc\nlet x := 1"
        let lineTokens = try LilaLexer.tokenize(source: lineSource)
        let lexerLineDoc = try XCTUnwrap(firstDocCommentToken(in: lineTokens))
        XCTAssertEqual(lexerLineDoc, " Indented doc")
        let lineParsed = try parseLila(source: lineSource)
        guard case .documented(let parserLineDoc, _) = lineParsed.first else {
            return XCTFail("Expected documented statement")
        }
        XCTAssertEqual(parserLineDoc, lexerLineDoc)

        let singleSpaceSource = "/// Doc\nlet y := 2"
        let singleSpaceDoc = try XCTUnwrap(firstDocCommentToken(in: try LilaLexer.tokenize(source: singleSpaceSource)))
        XCTAssertEqual(singleSpaceDoc, "Doc")
        let singleParsed = try parseLila(source: singleSpaceSource)
        guard case .documented(let parserSingleDoc, _) = singleParsed.first else {
            return XCTFail("Expected documented statement")
        }
        XCTAssertEqual(parserSingleDoc, singleSpaceDoc)

        let blockSource = "/**\n * Block doc\n * second line\n */\nlet z := 3"
        let blockTokens = try LilaLexer.tokenize(source: blockSource)
        let lexerBlockDoc = try XCTUnwrap(firstDocCommentToken(in: blockTokens))
        XCTAssertEqual(lexerBlockDoc, "\n Block doc\n second line\n ")
        let blockParsed = try parseLila(source: blockSource)
        guard case .documented(let parserBlockDoc, _) = blockParsed.first else {
            return XCTFail("Expected documented statement")
        }
        XCTAssertEqual(parserBlockDoc, lexerBlockDoc)

        let objectSource = """
        public object Box {
            /// Member doc
            public fn get() -> Int32 = 1
        }
        """
        let memberDoc = try XCTUnwrap(firstDocCommentToken(in: try LilaLexer.tokenize(source: objectSource)))
        XCTAssertEqual(memberDoc, "Member doc")
        let objectParsed = try parseLila(source: objectSource)
        guard case .objectDecl(_, _, _, _, _, _, _, _, _, _, _, _, let methods, _, _) = objectParsed.first else {
            return XCTFail("Expected objectDecl")
        }
        XCTAssertEqual(methods.first?.docComment, memberDoc)
    }

    // MARK: - Misplaced braceless module header diagnostics

    func testMisplacedBracelessModuleHeaderDiagnosticPointsAtHeader() {
        let source = "let x := 1\n\n  module Later\n// trailing comment\n"
        XCTAssertThrowsError(try parseLila(source: source, fileName: "mod.lila")) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(err)")
            }
            XCTAssertEqual(
                parseErr.message,
                "braceless module 'Later' is only allowed as the first declaration in a file"
            )
            XCTAssertEqual(parseErr.file, "mod.lila")
            XCTAssertEqual(parseErr.line, 3)
            XCTAssertEqual(parseErr.column, 3)
            XCTAssertEqual(parseErr.span?.file, "mod.lila")
            XCTAssertEqual(parseErr.span?.line, 3)
            XCTAssertEqual(parseErr.span?.column, 3)
            XCTAssertEqual(parseErr.span?.endLine, 3)
            XCTAssertEqual(parseErr.span?.endColumn, 3)
        }

        let documentedSource = "let x := 1\n/// Header doc\nmodule Later\n"
        XCTAssertThrowsError(try parseLila(source: documentedSource, fileName: "doc.lila")) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(err)")
            }
            XCTAssertEqual(parseErr.line, 3)
            XCTAssertEqual(parseErr.column, 1)
        }
    }
}
