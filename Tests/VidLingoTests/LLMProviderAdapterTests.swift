import Foundation
import XCTest
@testable import VidLingo

final class LLMProviderAdapterTests: XCTestCase {
    func testChatVisionRequestCarriesSystemPromptAndFrames() throws {
        let request = ChatCompletionsProviderAdapter.visionBody(
            model: "gpt-4o-mini",
            system: "只根据画面回答",
            userText: "输出 JSON",
            frameJPEGData: [Data([0x01, 0x02]), Data([0x03])],
            options: LLMGenerationOptions(temperature: 0.1, maxTokens: 80, maxFrameCount: 1)
        )
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "gpt-4o-mini")

        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")

        let content = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "text")
        XCTAssertEqual(content[1]["type"] as? String, "image_url")
    }

    func testInvalidVisualResponseCanUseNoSpeechFallback() {
        XCTAssertTrue(LLMTranslationError.visualResponseInvalid.allowsVisionFallback)
    }

    func testIncompleteResponseHasClearError() {
        XCTAssertTrue(LLMTranslationError.incompleteResponse("Rootify").localizedDescription.contains("结果不完整"))
    }

    func testCombinedOutputFallbackAllowsOnlyEmptyOrLengthLimitedText() {
        XCTAssertTrue(LLMTranslationError.emptyOutput("Rootify").allowsCombinedOutputFallback)
        XCTAssertTrue(LLMTranslationError.outputLengthExceeded("Rootify").allowsCombinedOutputFallback)
        XCTAssertTrue(LLMTranslationError.outputLengthExceeded("Rootify").localizedDescription.contains("请将视频分成较短片段后重试"))
        XCTAssertFalse(LLMTranslationError.incompleteResponse("Rootify").allowsCombinedOutputFallback)
        XCTAssertFalse(LLMTranslationError.requestTimedOut(provider: "Rootify").allowsCombinedOutputFallback)
        XCTAssertFalse(LLMTranslationError.requestFailed(provider: "Rootify", statusCode: 401, message: nil).allowsCombinedOutputFallback)
    }

    func testVisionFallbackRequiresUnsupportedContentEvidenceAndRejectsModeration() {
        let unsupportedImage = LLMTranslationError.requestFailed(
            provider: "Rootify",
            statusCode: 400,
            message: "image_url content is not supported by this model"
        )
        let inputBlocked = LLMTranslationError.requestFailed(
            provider: "Rootify",
            statusCode: 400,
            message: "image input was blocked"
        )
        let moderationCode = LLMTranslationError.requestFailedWithCode(
            provider: "Rootify",
            statusCode: 400,
            message: "image input was blocked",
            code: "content_policy_violation"
        )
        let compatibleLegacyWording = LLMTranslationError.requestFailed(
            provider: "Rootify",
            statusCode: 400,
            message: "Invalid content type. image_url is only supported by certain models."
        )

        XCTAssertTrue(unsupportedImage.allowsVisionFallback)
        XCTAssertTrue(compatibleLegacyWording.allowsVisionFallback)
        XCTAssertFalse(inputBlocked.allowsVisionFallback)
        XCTAssertFalse(moderationCode.allowsVisionFallback)
    }

    func testNormalizesMessageAndBothStructuredModerationSignals() throws {
        let data = Data(#"{"error":{"message":"image_url is not supported: content_policy_violation","code":"invalid_request_error","type":"content-filtered"}}"#.utf8)
        let response = try JSONDecoder().decode(ChatErrorResponse.self, from: data)
        let error = LLMTranslationError.requestFailedWithCode(
            provider: "Rootify",
            statusCode: 400,
            message: response.error.message,
            code: try XCTUnwrap(response.error.fallbackClassificationCodes)
        )

        XCTAssertFalse(error.allowsVisionFallback)
    }

    func testChatErrorResponseKeepsStructuredCodeAndType() throws {
        let data = Data(#"{"error":{"message":"image input was blocked","code":400,"type":"policy_error"}}"#.utf8)

        let response = try JSONDecoder().decode(ChatErrorResponse.self, from: data)
        XCTAssertEqual(response.error.message, "image input was blocked")
        XCTAssertEqual(response.error.code, "400")
        XCTAssertEqual(response.error.type, "policy_error")
    }

    func testChatRequestKeepsDefaultReasoning() throws {
        let request = ChatCompletionRequest(model: "gpt-5.6-luna", messages: [ChatMessage(role: "user", content: "翻译")], stream: false, temperature: 0.2, maxTokens: 2500)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertNil(payload["reasoning_effort"])
        XCTAssertNil(payload["enable_thinking"])
        XCTAssertNil(payload["translation_options"])
    }
}
