import Foundation

/// Kept separate from `LiveTranslationSession.swift` so standalone replay
/// scripts for one provider do not have to compile every other client.
extension CredentialStore.ForProvider {
    /// Localization key for why these credentials cannot start a session, or nil if usable.
    nonisolated var validationErrorKey: String? {
        switch self {
        case .gemini(let credentials):
            return credentials.isComplete ? nil : TranslationProvider.gemini.missingCredentialsKey
        case .qwen(let credentials):
            guard credentials.isComplete else { return TranslationProvider.qwen.missingCredentialsKey }
            return QwenTranslationClient.Config(
                apiKey: credentials.apiKey, workspaceID: credentials.workspaceID, targetLanguage: nil
            ).url == nil ? "error.invalidWorkspaceID" : nil
        case .doubao(let credentials):
            return credentials.isComplete ? nil : TranslationProvider.doubao.missingCredentialsKey
        case .openai(let credentials):
            guard credentials.isComplete else { return TranslationProvider.openai.missingCredentialsKey }
            return OpenAITranslationClient.Config.translationURL(baseURL: credentials.baseURL) == nil
                ? "error.invalidOpenAIBaseURL" : nil
        }
    }
}

extension TranslationProvider {
    #if DEBUG
    nonisolated static func makeSession(
        credentials: CredentialStore.ForProvider,
        region: QwenTranslationClient.Config.Region,
        sourceLanguage: String,
        targetLanguage: String?,
        wantsAudio: Bool,
        phrases: [String: String] = [:],
        voice: TranslationVoice = .preset,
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
        region: QwenTranslationClient.Config.Region,
        sourceLanguage: String,
        targetLanguage: String?,
        wantsAudio: Bool,
        phrases: [String: String] = [:],
        voice: TranslationVoice = .preset,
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
        region: QwenTranslationClient.Config.Region,
        sourceLanguage: String,
        targetLanguage: String?,
        wantsAudio: Bool,
        phrases: [String: String],
        voice: TranslationVoice,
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
            return QwenTranslationClient(
                config: QwenTranslationClient.Config(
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
