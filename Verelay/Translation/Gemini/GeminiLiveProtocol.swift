import Foundation

/// Wire codec for Google Gemini 4 Live Translate over `BidiGenerateContent`
/// (both Vertex AI global `v1` and Gemini Developer API `v1beta`).
nonisolated enum GeminiLiveProtocol {
    static let modelName = "gemini-4-live-translate"
    static let defaultVoiceName = CredentialStore.GeminiCredentials.defaultVoiceName

    static let vertexURL = URL(
        string: "wss://aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1.LlmBidiService/BidiGenerateContent"
    )!
    static let developerURL = URL(
        string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )!

    enum Endpoint: Sendable {
        case vertex(projectID: String, quotaProjectID: String?, accessToken: String)
        case developer(apiKey: String)

        var modelResource: String {
            switch self {
            case .vertex(let projectID, _, _):
                "projects/\(projectID)/locations/global/publishers/google/models/\(modelName)"
            case .developer:
                "models/\(modelName)"
            }
        }
    }

    enum CloseDisposition: Sendable, Equatable {
        case inactivity
        case authInvalid
        case fatal
        case transient
    }

    struct ServerContent: Sendable, Equatable {
        let inputText: String?
        let outputText: String?
        let audioChunks: [Data]
        let strippedControlMarker: Bool
    }

    enum ServerMessage: Sendable, Equatable {
        case setupComplete
        case serverContent(ServerContent)
        case goAway(timeLeft: TimeInterval)
        case error(String)
        case ignored
    }

    #if DEBUG
    static func makeWebSocketRequest(endpoint: Endpoint, customURL: URL? = nil) -> URLRequest {
        let url: URL
        switch endpoint {
        case .vertex: url = customURL ?? vertexURL
        case .developer: url = customURL ?? developerURL
        }
        return applyHeaders(to: URLRequest(url: url), endpoint: endpoint)
    }
    #else
    static func makeWebSocketRequest(endpoint: Endpoint) -> URLRequest {
        let url: URL
        switch endpoint {
        case .vertex: url = vertexURL
        case .developer: url = developerURL
        }
        return applyHeaders(to: URLRequest(url: url), endpoint: endpoint)
    }
    #endif

    private static func applyHeaders(to base: URLRequest, endpoint: Endpoint) -> URLRequest {
        var request = base
        request.timeoutInterval = 30
        switch endpoint {
        case .vertex(_, let quotaProjectID, let accessToken):
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            if let quota = quotaProjectID, !quota.isEmpty {
                request.setValue(quota, forHTTPHeaderField: "x-goog-user-project")
            }
        case .developer(let apiKey):
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }
        return request
    }

    /// Official Live Translate language table distinguishes `zh-Hans` and `zh-Hant`;
    /// bare `zh` defaults to Traditional Chinese on Vertex AI.
    static func mapLanguageCode(_ code: String) -> String {
        code == "zh" ? "zh-Hans" : code
    }

    static func setupPayload(
        modelResource: String,
        sourceLanguage: String,
        targetLanguage: String?,
        echoTargetLanguage: Bool,
        phrases: [String: String],
        voice: TranslationVoice,
        presetVoiceName: String
    ) -> String {
        let translates = targetLanguage != nil
        // `gemini-4-live-translate` requires AUDIO modality and a target
        // language even when Verelay only displays source transcription.
        let effectiveTarget = mapLanguageCode(
            targetLanguage ?? (sourceLanguage == "zh" ? "en" : "zh")
        )

        var generationConfig: [String: Any] = [
            "responseModalities": ["AUDIO"],
            "translationConfig": [
                "targetLanguageCode": effectiveTarget,
                "echoTargetLanguage": translates ? echoTargetLanguage : false,
            ],
        ]

        if translates, case .preset = voice {
            let trimmed = presetVoiceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = trimmed.isEmpty ? defaultVoiceName : trimmed
            generationConfig["speechConfig"] = [
                "voiceConfig": [
                    "prebuiltVoiceConfig": [
                        "voiceName": chosen,
                    ],
                ],
            ]
        }

        var setup: [String: Any] = [
            "model": modelResource,
            "generationConfig": generationConfig,
            "inputAudioTranscription": [String: Any](),
        ]
        if translates {
            setup["outputAudioTranscription"] = [String: Any]()
            let instruction = formatTranslationInstruction(
                sourceLanguage: sourceLanguage,
                targetLanguage: effectiveTarget,
                phrases: phrases
            )
            setup["systemInstruction"] = [
                "parts": [["text": instruction]],
            ]
        }

        let root: [String: Any] = ["setup": setup]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private static func englishLanguageName(for code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    private static func formatTranslationInstruction(
        sourceLanguage: String,
        targetLanguage: String,
        phrases: [String: String]
    ) -> String {
        let sourceName = englishLanguageName(for: sourceLanguage)
        let targetName = englishLanguageName(for: targetLanguage)
        let base = "The speaker mainly speaks \(sourceName) and sometimes uses \(targetName) words or phrases. "
            + "Interpret all speech as \(sourceName) or \(targetName) only, never as any other language, "
            + "and translate it into \(targetName)."
        guard let glossary = formatGlossaryInstruction(phrases) else {
            return base
        }
        return base + "\n\n" + glossary
    }

    private static func formatGlossaryInstruction(_ phrases: [String: String]) -> String? {
        guard !phrases.isEmpty else { return nil }
        let lines = phrases.keys.sorted().map { source -> String in
            let target = phrases[source] ?? ""
            if source == target {
                return "- Keep '\(source)' untranslated."
            }
            return "- Translate '\(source)' as '\(target)'."
        }
        return "Follow this terminology glossary when translating:\n" + lines.joined(separator: "\n")
    }

    static func audioChunkPayload(_ pcm: Data) -> String {
        "{\"realtimeInput\":{\"audio\":{\"mimeType\":\"audio/pcm;rate=16000\",\"data\":\"\(pcm.base64EncodedString())\"}}}"
    }

    static func decodeServerMessage(_ data: Data) -> ServerMessage {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .ignored
        }
        if json["setupComplete"] != nil {
            return .setupComplete
        }
        if let errorObj = json["error"] as? [String: Any] {
            let message = (errorObj["message"] as? String)
                ?? (errorObj["status"] as? String)
                ?? "Gemini Live error"
            return .error(message)
        }
        if let goAway = json["goAway"] as? [String: Any] {
            let timeLeft = parseDurationSeconds(goAway["timeLeft"] as? String) ?? 50
            return .goAway(timeLeft: timeLeft)
        }
        if let sc = json["serverContent"] as? [String: Any] {
            let input = stripControlMarkers((sc["inputTranscription"] as? [String: Any])?["text"] as? String)
            let output = stripControlMarkers((sc["outputTranscription"] as? [String: Any])?["text"] as? String)
            var audioChunks: [Data] = []
            if let modelTurn = sc["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    guard let inline = part["inlineData"] as? [String: Any],
                          let b64 = inline["data"] as? String,
                          let raw = Data(base64Encoded: b64) else { continue }
                    if let mime = inline["mimeType"] as? String,
                       !mime.isEmpty, !mime.lowercased().hasPrefix("audio/pcm") {
                        continue
                    }
                    audioChunks.append(raw)
                }
            }
            return .serverContent(ServerContent(
                inputText: input.text,
                outputText: output.text,
                audioChunks: audioChunks,
                strippedControlMarker: input.stripped || output.stripped
            ))
        }
        return .ignored
    }

    private static let catchUpMarker = "[catch-up>"

    private static func stripControlMarkers(_ text: String?) -> (text: String?, stripped: Bool) {
        guard let text, text.contains(catchUpMarker) else { return (text, false) }
        var result = text
        // Only collapse a duplicate space when spaces exist on both sides of the
        // marker; single-sided spaces may be the sole separator across chunks.
        while let range = result.range(of: catchUpMarker) {
            let hasSpaceBefore = range.lowerBound > result.startIndex
                && result[result.index(before: range.lowerBound)] == " "
            let hasSpaceAfter = range.upperBound < result.endIndex
                && result[range.upperBound] == " "
            let removeStart = (hasSpaceBefore && hasSpaceAfter)
                ? result.index(before: range.lowerBound) : range.lowerBound
            result.removeSubrange(removeStart..<range.upperBound)
        }
        // Whitespace left on its own may be the only separator between chunks.
        return (result.isEmpty ? nil : result, true)
    }

    /// Vertex AI emits Traditional Chinese in `inputTranscription` for Mandarin
    /// speech regardless of `targetLanguageCode`. Convert only when the source
    /// is Chinese so Japanese Kanji is never altered.
    static func normalizeSourceText(_ text: String, sourceLanguage: String) -> String {
        guard sourceLanguage == "zh", !text.isEmpty else { return text }
        return text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }

    /// Matches concurrent-session / rate-limit rejections that may clear once an
    /// overlapping handover connection closes.
    static func isQuotaError(_ reason: String) -> Bool {
        let lowered = reason.lowercased()
        let quotaMarkers = [
            "quota", "resource_exhausted", "resource exhausted",
            "rate limit", "concurrent", "429",
        ]
        return quotaMarkers.contains(where: { lowered.contains($0) })
    }

    static func classifyClose(code: Int, reason: String) -> CloseDisposition {
        let lowered = reason.lowercased()
        if code == 1007 {
            return .fatal
        }
        // Check quota, billing, and permission failures before 1008 auth
        // markers or 1011 transient handling so messages mentioning "tokens"
        // (e.g. input tokens per minute) never trigger OAuth refresh loops.
        let fatalMarkers = [
            "quota", "billing", "arrear", "insufficient",
            "resource_exhausted", "resource exhausted", "rate limit",
            "permission", "not enabled", "api has not been used", "not found",
        ]
        if fatalMarkers.contains(where: { lowered.contains($0) }) {
            return .fatal
        }
        if code == 1008 {
            if lowered.contains("inactivity") || lowered.contains("idle") {
                return .inactivity
            }
            let authMarkers = [
                "unauthenticated", "authentication", "credential", "expired",
                "invalid_token", "invalid token", "access token", "oauth",
                "api key", "api_key",
            ]
            if authMarkers.contains(where: { lowered.contains($0) }) {
                return .authInvalid
            }
            return .fatal
        }
        switch code {
        case 1000, 1001, 1005, 1006, 1011, 1012, 1013, 0:
            return .transient
        default:
            return .fatal
        }
    }

    private static func parseDurationSeconds(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("s") else { return TimeInterval(trimmed) }
        return TimeInterval(trimmed.dropLast())
    }
}
