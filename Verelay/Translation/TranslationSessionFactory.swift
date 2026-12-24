import Foundation

/// Kept separate from `LiveTranslationSession.swift` so standalone replay
/// scripts for one provider do not have to compile every other client.
extension CredentialStore.ForProvider {
    nonisolated var isComplete: Bool {
        switch self {
        case .gemini(let credentials): credentials.isComplete
        case .qwen(let credentials): credentials.isComplete
        case .doubao(let credentials): credentials.isComplete
        case .openai(let credentials): credentials.isComplete
        }
    }
}

extension TranslationProvider {
    #if DEBUG
    nonisolated static func makeSession(
        credentials: CredentialStore.ForProvider,
        region: TranslationClient.Config.Region,
        sourceLanguage: String,
        targetLanguage: String?,
        wantsAudio: Bool,
        phrases: [String: String] = [:],
        voice: TranslationClient.Config.Voice = .preset,
        diagnosticLabel: String = "unspecified",
        geminiCustomURL: URL? = nil
    ) -> any LiveTranslationSession {
        buildSession(
            credentials: credentials,
            region: region,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            wantsAudio: wantsAudio,
            phrases: phrases,
            voice: voice,
            diagnosticLabel: diagnosticLabel,
            geminiCustomURL: geminiCustomURL
        )
    }
    #else
    nonisolated static func makeSession(
        credentials: CredentialStore.ForProvider,
        region: TranslationClient.Config.Region,
        sourceLanguage: String,
        targetLanguage: String?,
        wantsAudio: Bool,
        phrases: [String: String] = [:],
        voice: TranslationClient.Config.Voice = .preset,
        diagnosticLabel: String = "unspecified"
    ) -> any LiveTranslationSession {
        buildSession(
            credentials: credentials,
            region: region,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            wantsAudio: wantsAudio,
            phrases: phrases,
            voice: voice,
            diagnosticLabel: diagnosticLabel
        )
    }
    #endif

    private nonisolated static func buildSession(
        credentials: CredentialStore.ForProvider,
        region: TranslationClient.Config.Region,
        sourceLanguage: String,
        targetLanguage: String?,
        wantsAudio: Bool,
        phrases: [String: String],
        voice: TranslationClient.Config.Voice,
        diagnosticLabel: String,
        geminiCustomURL: URL? = nil
    ) -> any LiveTranslationSession {
        switch credentials {
        case .gemini(let gemini):
            let auth: GeminiTranslationClient.Auth = switch gemini.authMode {
            case .vertexADC:
                .vertexADC(projectOverride: gemini.projectID)
            case .apiKey:
                .developerAPIKey(gemini.apiKey)
            }
            var config = GeminiTranslationClient.Config(
                auth: auth,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                wantsAudio: wantsAudio,
                phrases: phrases,
                voice: voice,
                presetVoiceName: gemini.voiceName,
                echoTargetLanguage: gemini.echoTargetLanguage
            )
            #if DEBUG
            config.customURL = geminiCustomURL
            #endif
            return GeminiTranslationClient(config: config, diagnosticLabel: diagnosticLabel)
        case .openai(let openai):
            return OpenAITranslationClient(
                config: .init(
                    apiKey: openai.apiKey,
                    baseURL: openai.baseURL,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    wantsAudio: wantsAudio
                ),
                diagnosticLabel: diagnosticLabel
            )
        case .qwen(let qwen):
            return TranslationClient(
                config: TranslationClient.Config(
                    apiKey: qwen.apiKey,
                    workspaceID: qwen.workspaceID,
                    region: region,
                    targetLanguage: targetLanguage,
                    sourceLanguage: sourceLanguage,
                    wantsAudio: wantsAudio,
                    phrases: phrases,
                    voice: voice
                ),
                diagnosticLabel: diagnosticLabel
            )
        case .doubao(let doubao):
            return DoubaoTranslationClient(
                config: DoubaoTranslationClient.Config(
                    appID: doubao.appID,
                    accessToken: doubao.accessToken,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    wantsAudio: wantsAudio,
                    phrases: phrases,
                    voice: voice,
                    presetSpeakerID: doubao.speakerID
                ),
                diagnosticLabel: diagnosticLabel
            )
        }
    }
}
