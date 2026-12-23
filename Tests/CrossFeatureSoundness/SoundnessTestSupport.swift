import XCTest
@testable import LilaCompiler

enum SoundnessTestSupport {
    static func compileAndVerifyIR(
        _ source: String,
        files: [LilaSourceFile]? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        requireEntryFile: Bool = false,
        checkValueRecursiveLayouts: Bool = true
    ) throws -> (ir: IRModule, warnings: [LilaCompileWarning]) {
        let sourceFiles = files ?? [LilaSourceFile(name: "main.lila", source: source)]
        let parsedFiles = try sourceFiles.map { file in
            LilaParsedFile(name: file.name, statements: try parseLila(source: file.source, fileName: file.name))
        }
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsedFiles,
            requireEntryFile: requireEntryFile,
            defaultStrictness: strictness,
            buildMode: buildMode
        )
        let ir = try LilaIRLowerer.lowerProgram(checked.lowered)
        try IRVerifier.verify(ir, checkValueRecursiveLayouts: checkValueRecursiveLayouts)
        return (ir, checked.warnings)
    }

    static func runAndVerify(
        _ source: String,
        files: [LilaSourceFile]? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (stdout: String, stderr: String, warnings: [LilaCompileWarning], ir: IRModule) {
        let (ir, _) = try compileAndVerifyIR(
            source,
            files: files,
            strictness: strictness,
            buildMode: buildMode,
            requireEntryFile: false
        )
        let sourceFiles = files ?? [LilaSourceFile(name: "main.lila", source: source)]
        let captured = try await LilaRunner.runAndCaptureIOWithWarnings(
            files: sourceFiles,
            strictness: strictness,
            buildMode: buildMode
        )
        _ = (file, line)
        return (captured.stdout, captured.stderr, captured.warnings, ir)
    }

    static func assertCompileError(
        _ source: String,
        files: [LilaSourceFile]? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        expectedLine: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) {
        do {
            let sourceFiles = files ?? [LilaSourceFile(name: "main.lila", source: source)]
            try LilaRunner.checkOnly(
                files: sourceFiles,
                strictness: strictness,
                buildMode: buildMode
            )
            XCTFail("Expected LilaCompileError, but compilation succeeded for:\n\(source)", file: file, line: line)
        } catch let error as LilaCompileError {
            XCTAssertNotNil(error.span, "Expected SourceSpan on compile error: \(error)", file: file, line: line)
            if let expectedLine {
                XCTAssertEqual(error.span?.line, expectedLine, "Unexpected error line for: \(error)", file: file, line: line)
            }
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    static func assertParseError(
        _ source: String,
        messageContaining: String,
        expectedLine: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            _ = try parseLila(source: source, fileName: "main.lila")
            XCTFail("Expected LilaParseError, but parsing succeeded for:\n\(source)", file: file, line: line)
        } catch let error as LilaParseError {
            XCTAssertTrue(
                error.message.localizedCaseInsensitiveContains(messageContaining),
                "Expected '\(error.message)' to contain '\(messageContaining)'",
                file: file,
                line: line
            )
            XCTAssertNotNil(error.span, "Expected SourceSpan on parse error '\(error.message)'", file: file, line: line)
            if let expectedLine {
                XCTAssertEqual(error.line, expectedLine, file: file, line: line)
            }
        } catch {
            XCTFail("Expected LilaParseError, got \(error)", file: file, line: line)
        }
    }

    static func assertRuntimeError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaRuntimeError) -> Void
    ) async {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(
                source: source,
                strictness: strictness,
                buildMode: buildMode
            )
            XCTFail("Expected LilaRuntimeError, but execution succeeded for:\n\(source)", file: file, line: line)
        } catch let error as LilaRuntimeError {
            check(error)
        } catch {
            XCTFail("Expected LilaRuntimeError, got \(error)", file: file, line: line)
        }
    }
}
