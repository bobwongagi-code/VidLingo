import XCTest
@testable import VidLingoCore

final class LLMResponseParserTests: XCTestCase {
    func testParsesChatCompletionStringContent() throws {
        let data = Data(#"{"choices":[{"message":{"content":"译文"}}]}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "译文")
    }

    func testParsesContentBlocks() throws {
        let data = Data(#"{"choices":[{"message":{"content":[{"type":"text","text":"第一句"},{"type":"text","text":"第二句"}]}}]}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "第一句第二句")
    }

    func testParsesResponsesOutputText() throws {
        let data = Data(#"{"output_text":"Responses 译文"}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "Responses 译文")
    }

    func testParsesLegacyTextChoice() throws {
        let data = Data(#"{"choices":[{"text":"Text completion 译文"}]}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "Text completion 译文")
    }

    func testRejectsEmptyOutput() {
        let data = Data(#"{"choices":[{"message":{"content":[]}}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .emptyOutput)
        }
    }

    func testClassifiesLengthLimitedChatCompletionSeparately() {
        let data = Data(#"{"choices":[{"message":{"content":"部分译文"},"finish_reason":"length"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .outputLengthExceeded)
        }
    }

    func testRejectsContentFilteredChatCompletion() {
        let data = Data(#"{"choices":[{"message":{"content":"部分译文"},"finish_reason":"content_filter"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testRejectsToolCallChatCompletionDespitePartialTextAndLengthSignal() {
        let data = Data(#"{"choices":[{"message":{"content":"部分译文","tool_calls":[{"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{}"}}]},"finish_reason":"length"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testRejectsToolCallChatCompletionDespitePartialText() {
        let data = Data(#"{"choices":[{"message":{"content":"部分译文","tool_calls":[{"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testRejectsLegacyFunctionCallChatCompletionDespitePartialText() {
        let data = Data(#"{"choices":[{"message":{"content":"部分译文","function_call":{"name":"lookup","arguments":"{}"}},"finish_reason":"function_call"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testClassifiesLengthLimitedResponsesPayloadSeparately() {
        let data = Data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output_text":"部分译文"}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .outputLengthExceeded)
        }
    }

    func testClassifiesIncompleteResponsesOutputItemWithLengthReason() {
        let data = Data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","status":"incomplete","content":[{"type":"output_text","text":"部分译文"}]}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .outputLengthExceeded)
        }
    }

    func testDoesNotClassifyMixedUpstreamErrorAndLengthAsRecoverable() {
        let data = Data(#"{"status":"failed","error":{"message":"gateway failed"},"incomplete_details":{"reason":"max_output_tokens"},"output_text":"部分译文"}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testDoesNotAllowLengthFallbackWhenOutputItemIsFiltered() {
        let data = Data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","status":"incomplete","incomplete_details":{"reason":"content_filter"},"content":[{"type":"output_text","text":"部分译文"}]}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testDoesNotClassifyContentFilteringAsRecoverable() {
        let data = Data(#"{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output_text":"部分译文"}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testDoesNotClassifyRefusalAsRecoverableWhenMixedWithLength() {
        let data = Data(#"{"choices":[{"message":{"refusal":"不能处理","content":"部分译文"},"finish_reason":"length"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testDoesNotClassifyCancelledOrInProgressResponsesAsRecoverable() {
        for status in ["cancelled", "in_progress", "queued"] {
            let data = Data("{\"status\":\"\(status)\",\"output_text\":\"\"}".utf8)
            XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
                XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
            }
        }
    }

    func testDoesNotClassifyUnknownStopReasonAsRecoverable() {
        let data = Data(#"{"choices":[{"message":{"content":"部分译文"},"finish_reason":"future_reason"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
        }
    }

    func testEmptyTerminalResponsesEnvelopeIsRecoverable() {
        let data = Data(#"{"status":"completed","output":[],"output_text":""}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .emptyOutput)
        }
    }

    func testEmptyTerminalChatEnvelopeIsRecoverable() {
        let data = Data(#"{"choices":[{"message":{"content":""},"finish_reason":"stop"}]}"#.utf8)

        XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
            XCTAssertEqual(error as? LLMResponseParserError, .emptyOutput)
        }
    }

    func testEmptyChoicesWithoutMessageContentAreNotRecoverable() {
        for json in [#"{"choices":[]}"#, #"{"choices":[{}]}"#] {
            let data = Data(json.utf8)
            XCTAssertThrowsError(try LLMResponseParser.outputText(from: data)) { error in
                XCTAssertEqual(error as? LLMResponseParserError, .incompleteOutput)
            }
        }
    }

    func testAcceptsCompletedResponsesPayload() throws {
        let data = Data(#"{"status":"completed","output_text":"完整译文"}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "完整译文")
    }

    func testAcceptsCompletedChatCompletion() throws {
        let data = Data(#"{"choices":[{"message":{"content":"完整译文"},"finish_reason":"stop"}]}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "完整译文")
    }

    func testAcceptsResponsesTextInOutputObject() throws {
        let data = Data(#"{"output":{"content":[{"text":"Responses 译文"}]}}"#.utf8)

        XCTAssertEqual(try LLMResponseParser.outputText(from: data), "Responses 译文")
    }
}
