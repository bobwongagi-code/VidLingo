import Foundation
import VidLingoCore

struct LLMGenerationOptions: Sendable {
    let temperature: Double?
    let maxTokens: Int
    let maxFrameCount: Int

    init(
        temperature: Double?,
        maxTokens: Int,
        maxFrameCount: Int = 0
    ) {
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.maxFrameCount = maxFrameCount
    }
}

struct ChatCompletionsProviderAdapter: Sendable {
    func sendText(
        request: URLRequest,
        model: String,
        system: String,
        userText: String,
        options: LLMGenerationOptions,
        provider: TranslationProviderID
    ) async throws -> String {
        let messages = system.isEmpty
            ? [ChatMessage(role: "user", content: userText)]
            : [
                ChatMessage(role: "system", content: system),
                ChatMessage(role: "user", content: userText)
            ]
        let body = ChatCompletionRequest(
            model: model,
            messages: messages,
            stream: false,
            temperature: options.temperature,
            maxTokens: options.maxTokens
        )
        return try await LLMHTTPClient.sendChat(request: request, body: body, provider: provider)
    }

    func sendVision(
        request: URLRequest,
        model: String,
        system: String,
        userText: String,
        frameJPEGData: [Data],
        options: LLMGenerationOptions,
        provider: TranslationProviderID
    ) async throws -> String {
        let body = Self.visionBody(
            model: model,
            system: system,
            userText: userText,
            frameJPEGData: frameJPEGData,
            options: options
        )
        return try await LLMHTTPClient.sendChat(request: request, body: body, provider: provider)
    }

    static func visionBody(
        model: String,
        system: String,
        userText: String,
        frameJPEGData: [Data],
        options: LLMGenerationOptions
    ) -> ChatCompletionRequest<VisionChatMessage> {
        let images = frameJPEGData.prefix(options.maxFrameCount).map { data in
            VisionContent(
                type: "image_url",
                text: nil,
                imageURL: VisionImageURL(url: "data:image/jpeg;base64,\(data.base64EncodedString())")
            )
        }
        let messages = (system.isEmpty ? [] : [
            VisionChatMessage(
                role: "system",
                content: [VisionContent(type: "text", text: system, imageURL: nil)]
            )
        ]) + [
            VisionChatMessage(
                role: "user",
                content: [VisionContent(type: "text", text: userText, imageURL: nil)] + images
            )
        ]
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            stream: false,
            temperature: options.temperature,
            maxTokens: options.maxTokens
        )
    }
}

enum LLMHTTPClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 240
        configuration.timeoutIntervalForResource = 300
        return URLSession(configuration: configuration)
    }()
    private static let customSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 240
        configuration.timeoutIntervalForResource = 300
        return URLSession(
            configuration: configuration,
            delegate: CustomEndpointRedirectDelegate(),
            delegateQueue: nil
        )
    }()

    static func sendChat<Body: Encodable>(
        request: URLRequest,
        body: Body,
        provider: TranslationProviderID
    ) async throws -> String {
        let data = try await data(for: request, body: body, provider: provider)
        do {
            return try LLMResponseParser.outputText(from: data)
        } catch LLMResponseParserError.emptyOutput {
            throw LLMTranslationError.emptyOutput(provider.title)
        } catch LLMResponseParserError.outputLengthExceeded {
            throw LLMTranslationError.outputLengthExceeded(provider.title)
        } catch LLMResponseParserError.incompleteOutput {
            throw LLMTranslationError.incompleteResponse(provider.title)
        } catch {
            throw LLMTranslationError.invalidResponse
        }
    }

    private static func data<Body: Encodable>(
        for baseRequest: URLRequest,
        body: Body,
        provider: TranslationProviderID
    ) async throws -> Data {
        var request = baseRequest
        request.httpBody = try JSONEncoder().encode(body)
        let activeSession = provider == .custom ? customSession : session
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await activeSession.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw LLMTranslationError.requestTimedOut(provider: provider.title)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LLMTranslationError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let errorResponse = try? JSONDecoder().decode(ChatErrorResponse.self, from: data)
            let message = errorResponse?.error.message.map(OfflineTranslationDiagnostics.sanitizedErrorDescription)
            if let code = errorResponse?.error.fallbackClassificationCodes {
                throw LLMTranslationError.requestFailedWithCode(
                    provider: provider.title,
                    statusCode: httpResponse.statusCode,
                    message: message,
                    code: code
                )
            }
            throw LLMTranslationError.requestFailed(
                provider: provider.title,
                statusCode: httpResponse.statusCode,
                message: message
            )
        }
        return data
    }
}

final class CustomEndpointRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func shouldFollow(from source: URL, to destination: URL) -> Bool {
        EndpointValidator.sameOrigin(source, destination)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let source = task.originalRequest?.url,
              let destination = request.url,
              Self.shouldFollow(from: source, to: destination) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

struct ChatCompletionRequest<Message: Encodable & Sendable>: Encodable, Sendable {
    let model: String
    let messages: [Message]
    let stream: Bool
    let temperature: Double?
    let maxTokens: Int?

    private enum CodingKeys: String, CodingKey {
        case model
        case messages
        case stream
        case temperature
        case maxTokens = "max_tokens"
    }
}

struct VisionChatMessage: Encodable, Sendable {
    let role: String
    let content: [VisionContent]
}

struct VisionContent: Encodable, Sendable {
    let type: String
    let text: String?
    let imageURL: VisionImageURL?

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case imageURL = "image_url"
    }
}

struct VisionImageURL: Encodable, Sendable {
    let url: String
}

struct ChatMessage: Codable, Sendable {
    let role: String
    let content: String
}

struct ChatErrorResponse: Decodable, Sendable {
    let error: ChatErrorBody
}

struct ChatErrorBody: Decodable, Sendable {
    let message: String?
    let code: String?
    let type: String?

    var fallbackClassificationCodes: String? {
        let values: [String] = [code, type].compactMap { value in
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return values.isEmpty ? nil : values.joined(separator: " ")
    }

    private enum CodingKeys: String, CodingKey {
        case message
        case code
        case type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try? container.decode(String.self, forKey: .message)
        code = Self.stringValue(in: container, forKey: .code)
        type = Self.stringValue(in: container, forKey: .type)
    }

    private static func stringValue(
        in container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> String? {
        if let value = try? container.decode(String.self, forKey: key) { return value }
        if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
        return nil
    }
}

enum LLMTranslationError: LocalizedError {
    case missingAPIKey(String)
    case missingModel
    case invalidEndpoint
    case invalidResponse
    case emptyOutput(String)
    case outputLengthExceeded(String)
    case incompleteResponse(String)
    case requestTimedOut(provider: String)
    case requestFailed(provider: String, statusCode: Int, message: String?)
    case requestFailedWithCode(provider: String, statusCode: Int, message: String?, code: String)
    case visualFramesMissing
    case visualModelUnsupported(String)
    case visualResponseInvalid

    var allowsVisionFallback: Bool {
        switch self {
        case .visualModelUnsupported, .visualResponseInvalid:
            return true
        case let .requestFailed(_, statusCode, message):
            return Self.allowsVisionFallback(statusCode: statusCode, message: message, code: nil)
        case let .requestFailedWithCode(_, statusCode, message, code):
            return Self.allowsVisionFallback(statusCode: statusCode, message: message, code: code)
        default:
            return false
        }
    }

    var allowsCombinedOutputFallback: Bool {
        switch self {
        case .emptyOutput, .outputLengthExceeded:
            return true
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case let .missingAPIKey(provider):
            AppText.translationAPIKeyMissing(provider)
        case .missingModel:
            AppText.translationModelMissing
        case .invalidEndpoint:
            AppText.translationEndpointInvalid
        case .invalidResponse:
            AppText.translationInvalidResponse
        case let .emptyOutput(provider):
            AppText.translationEmptyOutput(provider)
        case let .outputLengthExceeded(provider):
            "\(provider) 输出达到长度上限，结果不完整，请将视频分成较短片段后重试。"
        case let .incompleteResponse(provider):
            "\(provider) 返回的结果不完整或已被截断，可能受长度限制或内容过滤影响，请调整后重试。"
        case let .requestTimedOut(provider):
            AppText.translationRequestTimedOut(provider)
        case let .requestFailed(provider, statusCode, message),
             let .requestFailedWithCode(provider, statusCode, message, _):
            AppText.translationRequestFailed(provider: provider, statusCode: statusCode, message: message)
        case .visualFramesMissing:
            AppText.visualFramesMissing
        case let .visualModelUnsupported(provider):
            AppText.visualModelUnsupported(provider)
        case .visualResponseInvalid:
            AppText.translationInvalidResponse
        }
    }

    private static func allowsVisionFallback(statusCode: Int, message: String?, code: String?) -> Bool {
        guard statusCode == 400, let message else { return false }
        let normalized = normalizeFallbackSignal(message)
        let code = normalizeFallbackSignal(code ?? "")
        let moderationSignals = [
            "content policy", "content filter", "content filtered",
            "moderation", "safety", "refus", "blocked"
        ]
        guard !moderationSignals.contains(where: { code.contains($0) || normalized.contains($0) }) else {
            return false
        }

        let describesUnsupportedInput = [
            "does not support", "doesn't support", "not supported", "unsupported",
            "cannot use", "cannot accept", "does not accept", "expected a string",
            "expected string", "must be a string", "must be string", "only supports text",
            "only supported by certain models"
        ].contains { normalized.contains($0) }
        let describesContentInput = [
            "vision", "image", "multimodal", "image_url", "content type",
            "content array", "content block", "content"
        ].contains { normalized.contains($0) }
        return describesUnsupportedInput && describesContentInput
    }

    private static func normalizeFallbackSignal(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
