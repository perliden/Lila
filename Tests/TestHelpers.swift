import XCTest
@testable import LilaCompiler

func assertThrowsAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error to be thrown", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}

func assertEqualAsync<T: Equatable>(
    _ expression1: @autoclosure () async throws -> T,
    _ expression2: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) async rethrows {
    let val1 = try await expression1()
    let val2 = try await expression2()
    XCTAssertEqual(val1, val2, message(), file: file, line: line)
}

func assertParseError(
    _ source: String,
    fileName: String? = nil,
    messageContaining: String,
    expectedLine: Int? = nil,
    expectedColumn: Int? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        _ = try parseLila(source: source, fileName: fileName)
        XCTFail("Expected LilaParseError, but parsing succeeded for:\n\(source)", file: file, line: line)
    } catch let error as LilaParseError {
        XCTAssertTrue(
            error.message.localizedCaseInsensitiveContains(messageContaining),
            "Expected '\(error.message)' to contain '\(messageContaining)'",
            file: file,
            line: line
        )
        XCTAssertNotNil(error.span, "Expected parse error span for '\(error.message)'", file: file, line: line)
        if let expectedLine {
            XCTAssertEqual(error.line, expectedLine, file: file, line: line)
        }
        if let expectedColumn {
            XCTAssertEqual(error.column, expectedColumn, file: file, line: line)
        }
        if let fileName {
            XCTAssertEqual(error.file, fileName, file: file, line: line)
        }
    } catch {
        XCTFail("Expected LilaParseError, got \(error)", file: file, line: line)
    }
}
