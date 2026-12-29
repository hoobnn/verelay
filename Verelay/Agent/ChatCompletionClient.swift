import os
import Foundation

/// The smallest client for an OpenAI-compatible `chat/completions` endpoint:
/// Volcengine Ark (Doubao's chat models) by default, but any provider that
/// speaks the same schema works by changing the base URL.
nonisolated enum ChatCompletionClient {
    struct Message: Sendable, Equatable {
        enum Role: String, Sendable { case system, user, assistant }
        var role: Role
        var content: String
    }

    struct ServiceError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Most current chat models think before answering unless told not to,
    /// which is seconds of silence on a call. How to say so differs by
    /// platform, and so does the name of the length limit.
    static func requestBody(
        model: String, messages: [Message], platform: ChatPlatform = .custom
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
        ]
        switch platform {
        case .ark, .deepseek: body["thinking"] = ["type": "disabled"]
        case .bailian: body["enable_thinking"] = false
        case .openai:
            // Only the small models can skip reasoning altogether.
            body["reasoning_effort"] = ["gpt-6-luna", "gpt-6.1-terra"].contains(model) ? "none" : "low"
        case .minimax:
            // Cannot be turned off, but can be kept short and out of the reply.
            body["reasoning_effort"] = "low"
            body["reasoning_split"] = true
        case .custom: break
        }
        switch platform {
        case .openai, .minimax:
            // Counts the reasoning too. Neither takes a temperature.
            body["max_completion_tokens"] = thinkingLimit
        case .ark, .bailian, .deepseek, .custom:
            // A phone call wants the same answer twice, not a creative one.
            body["temperature"] = 0.4
            body["max_tokens"] = 400
        }
        return body
    }

    /// Room for the reasoning of a model that does think.
    private static let thinkingLimit = 4_000

    /// The parameters some models refuse, and what each model has refused so
    /// far, so only its first request pays for finding out.
    private static let optionalParameters = [
        "enable_thinking", "thinking", "reasoning_effort", "reasoning_split", "temperature",
        "max_tokens", "max_completion_tokens",
    ]
    private static let refused = OSAllocatedUnfairLock<[String: Set<String>]>(initialState: [:])

    /// Removes a refused parameter. One that kept the model from thinking
    /// takes the short length limit with it.
    static func remove(_ parameter: String, from body: inout [String: Any]) {
        body[parameter] = nil
        if parameter.contains("think") || parameter.contains("reasoning"), body["max_tokens"] != nil {
            body["max_tokens"] = thinkingLimit
        }
    }

    /// The parameter an error response objects to, if it is one we can drop.
    static func refusedParameter(in message: String, body: [String: Any]) -> String? {
        optionalParameters.first { body[$0] != nil && message.contains($0) }
    }

    /// Some gateways leave reasoning blocks at the head of a reply. An
    /// incomplete block has no safe spoken portion, even for a prose model.
    static func withoutReasoning(_ content: String) -> String {
        var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("<think>") {
            guard let end = text.range(of: "</think>") else { return "" }
            text = text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.localizedCaseInsensitiveContains("<think"),
              !text.localizedCaseInsensitiveContains("</think") else { return "" }
        return text
    }

    static func parseReply(_ data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError(message: String(decoding: data.prefix(400), as: UTF8.self))
        }
        if let error = object["error"] as? [String: Any] {
            throw ServiceError(message: error["message"] as? String ?? "chat request failed")
        }
        let first = (object["choices"] as? [[String: Any]])?.first
        if let reason = first?["finish_reason"], reason as? String != "stop" {
            throw ServiceError(message: "chat reply incomplete")
        }
        guard let message = first?["message"] as? [String: Any],
              let content = (message["content"] as? String).map(withoutReasoning),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServiceError(message: "chat reply had no content")
        }
        return content
    }

    static func complete(
        _ messages: [Message], credentials: CredentialStore.AgentCredentials,
        session: URLSession = .shared
    ) async throws -> String {
        guard let base = URL(string: credentials.baseURL) else {
            throw ServiceError(message: "invalid base URL")
        }
        var request = URLRequest(url: base.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(credentials.apiKey)", forHTTPHeaderField: "Authorization")
        let model = credentials.model
        let key = credentials.baseURL + "|" + model
        var body = requestBody(model: model, messages: messages, platform: credentials.platform)
        for parameter in refused.withLock({ $0[key] ?? [] }) { remove(parameter, from: &body) }
        while true {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else {
                return try parseReply(data)
            }
            let message = String(decoding: data, as: UTF8.self)
            guard [400, 422].contains(http.statusCode),
                  let parameter = refusedParameter(in: message, body: body) else {
                throw ServiceError(message: "HTTP \(http.statusCode): \(message.prefix(400))")
            }
            // Each pass removes one, so this ends.
            remove(parameter, from: &body)
            refused.withLock { _ = $0[key, default: []].insert(parameter) }
        }
    }
}
