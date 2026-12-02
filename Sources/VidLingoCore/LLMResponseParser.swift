import Foundation

public enum LLMResponseParserError: LocalizedError, Sendable, Equatable {
    case invalidJSON
    case emptyOutput
    case outputLengthExceeded
    case incompleteOutput

    public var errorDescription: String? {
        switch self {
        case .invalidJSON: "模型返回的 JSON 无法解析。"
        case .emptyOutput: "模型返回了空文本。"
        case .outputLengthExceeded: "模型输出达到长度上限，结果不完整。"
        case .incompleteOutput: "模型服务返回的结果不完整或无法确认，不能作为完整结果使用，请重试。"
        }
    }
}

/// Parses common Chat Completions, Responses, and content-block text structures.
public enum LLMResponseParser {
    public static func outputText(from data: Data) throws -> String {
        let payload: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LLMResponseParserError.invalidJSON
            }
            payload = object
        } catch let error as LLMResponseParserError {
            throw error
        } catch {
            throw LLMResponseParserError.invalidJSON
        }

        guard !isPresent(payload["error"]) else { throw LLMResponseParserError.incompleteOutput }

        var outputLimitReached = false
        var hasIncompleteStatus = false
        var hasTerminalChoice = false
        var hasEmptyChatContent = false
        try applyResponseState(
            status: payload["status"],
            details: payload["incomplete_details"],
            outputLimitReached: &outputLimitReached,
            hasIncompleteStatus: &hasIncompleteStatus
        )

        if let choices = payload["choices"] as? [[String: Any]] {
            for choice in choices {
                if let reason = (choice["finish_reason"] ?? choice["finishReason"]) as? String {
                    if isLengthReason(reason) {
                        outputLimitReached = true
                    } else if isTerminalReason(reason) {
                        hasTerminalChoice = true
                    } else {
                        throw LLMResponseParserError.incompleteOutput
                    }
                }
                guard let message = choice["message"] as? [String: Any] else { continue }
                if hasNonrecoverableMessageSignal(message) {
                    throw LLMResponseParserError.incompleteOutput
                }
                if let content = message["content"], isEmptyText(content) {
                    hasEmptyChatContent = true
                }
            }
        }

        let outputItems: [[String: Any]]
        if let array = payload["output"] as? [[String: Any]] {
            outputItems = array
        } else if let object = payload["output"] as? [String: Any] {
            outputItems = [object]
        } else {
            outputItems = []
        }
        for item in outputItems {
            let type = (item["type"] as? String)?.lowercased() ?? ""
            if isToolType(type) || type == "refusal" || hasNonrecoverableMessageSignal(item) {
                throw LLMResponseParserError.incompleteOutput
            }
            try applyResponseState(
                status: item["status"],
                details: item["incomplete_details"],
                outputLimitReached: &outputLimitReached,
                hasIncompleteStatus: &hasIncompleteStatus
            )
        }

        if hasIncompleteStatus && !outputLimitReached {
            throw LLMResponseParserError.incompleteOutput
        }
        if outputLimitReached {
            throw LLMResponseParserError.outputLengthExceeded
        }

        // Keep the original candidate order and extraction behavior for successful responses.
        let candidates: [Any?] = [payload["output_text"], payload["choices"], payload["output"]]
        for candidate in candidates.compactMap({ $0 }) {
            if let text = extractText(candidate), !text.isEmpty {
                return text
            }
        }

        let hasTerminalEnvelope = (payload["status"] as? String)?.lowercased() == "completed"
            || hasTerminalChoice
            || hasEmptyChatContent
            || payload["output_text"] is String
            || payload["output"] is String
        guard hasTerminalEnvelope else { throw LLMResponseParserError.incompleteOutput }
        throw LLMResponseParserError.emptyOutput
    }

    private static func applyResponseState(
        status: Any?,
        details: Any?,
        outputLimitReached: inout Bool,
        hasIncompleteStatus: inout Bool
    ) throws {
        if let status {
            guard let status = status as? String else { throw LLMResponseParserError.incompleteOutput }
            switch status.lowercased() {
            case "completed": break
            case "incomplete": hasIncompleteStatus = true
            default: throw LLMResponseParserError.incompleteOutput
            }
        }
        guard let details, !(details is NSNull) else { return }
        guard let details = details as? [String: Any],
              let reason = details["reason"] as? String,
              isLengthReason(reason) else {
            throw LLMResponseParserError.incompleteOutput
        }
        outputLimitReached = true
    }

    private static func isLengthReason(_ reason: String) -> Bool {
        ["length", "max_tokens", "max_output_tokens", "max_completion_tokens", "token_limit"]
            .contains(reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func isTerminalReason(_ reason: String) -> Bool {
        ["stop", "stop_sequence", "end_turn", "completed"]
            .contains(reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func isToolType(_ type: String) -> Bool {
        ["tool_call", "tool_use", "function_call", "computer_call"].contains(type)
            || type.contains("tool") || type.hasSuffix("_call")
    }

    private static func hasNonrecoverableMessageSignal(_ message: [String: Any]) -> Bool {
        hasToolCalls(message["tool_calls"])
            || isPresent(message["function_call"])
            || hasValue(message["refusal"])
            || containsSpecialBlock(message["content"])
    }

    private static func hasValue(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let string = value as? String {
            return !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let array = value as? [Any] { return !array.isEmpty }
        if let dictionary = value as? [String: Any] { return !dictionary.isEmpty }
        return true
    }

    private static func isPresent(_ value: Any?) -> Bool {
        guard let value else { return false }
        return !(value is NSNull)
    }

    private static func hasToolCalls(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let calls = value as? [Any] { return !calls.isEmpty }
        return true
    }

    private static func containsSpecialBlock(_ value: Any?) -> Bool {
        let blocks = (value as? [[String: Any]])
            ?? (value as? [String: Any]).map { [$0] }
            ?? []
        return blocks.contains {
            let type = ($0["type"] as? String)?.lowercased() ?? ""
            return type == "refusal" || type == "content_filter" || type == "safety" || isToolType(type)
        }
    }

    private static func isEmptyText(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if let string = value as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if value is [Any] { return extractText(value) == nil }
        return false
    }

    private static func extractText(_ value: Any) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let values = value as? [Any] {
            let combined = values.compactMap(extractText).joined()
            return combined.isEmpty ? nil : combined
        }
        guard let dictionary = value as? [String: Any] else { return nil }
        if let message = dictionary["message"], let text = extractText(message) { return text }
        for key in ["text", "output_text", "content", "value"] {
            if let nested = dictionary[key], let text = extractText(nested) { return text }
        }
        return nil
    }
}
