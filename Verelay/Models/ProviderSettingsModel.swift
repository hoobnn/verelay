import Foundation
import Observation

/// Backs the translation service settings: one editable draft per service,
/// next to what the keychain holds, so looking at another service neither
/// switches to it nor loses what was typed.
@MainActor @Observable
final class ProviderSettingsModel {
    nonisolated struct Drafts: Equatable, Sendable {
        var qwen = CredentialStore.Credentials(apiKey: "", workspaceID: "")
        var doubao = CredentialStore.DoubaoCredentials(appID: "", accessToken: "")
        var gemini = CredentialStore.GeminiCredentials()
        var openai = CredentialStore.OpenAICredentials()

        func credentials(for provider: TranslationProvider) -> CredentialStore.ForProvider {
            switch provider {
            case .qwen: .qwen(.init(apiKey: qwen.apiKey.trimmed, workspaceID: qwen.workspaceID.trimmed))
            case .doubao: .doubao(.init(
                appID: doubao.appID.trimmed, accessToken: doubao.accessToken.trimmed,
                speakerID: doubao.speakerID.trimmed, cloneSpeakerID: doubao.cloneSpeakerID
            ))
            case .openai: .openai(.init(apiKey: openai.apiKey.trimmed, baseURL: openai.baseURL.trimmed))
            case .gemini: .gemini(.init(
                authMode: gemini.authMode, projectID: gemini.projectID.trimmed,
                apiKey: gemini.apiKey.trimmed, voiceName: gemini.voiceName.trimmed,
                echoTargetLanguage: gemini.echoTargetLanguage
            ))
            }
        }

        mutating func set(_ credentials: CredentialStore.ForProvider) {
            switch credentials {
            case .qwen(let value): qwen = value
            case .doubao(let value): doubao = value
            case .gemini(let value): gemini = value
            case .openai(let value): openai = value
            }
        }
    }

    /// The last thing done to a service's settings, shown beside the buttons.
    enum Notice: Equatable {
        case saved, cleared, keychainFailed
        case testing, testPassed, testFailed(String)
    }

    var drafts = Drafts() {
        didSet {
            for provider in TranslationProvider.allCases
            where drafts.credentials(for: provider) != oldValue.credentials(for: provider) {
                notices[provider] = nil
                tests.removeValue(forKey: provider)?.cancel()
            }
        }
    }
    private(set) var notices: [TranslationProvider: Notice] = [:]
    /// Services whose saved settings are enough to start a session.
    private(set) var configured: Set<TranslationProvider> = []
    private(set) var isLoaded = false

    private var saved = Drafts()
    @ObservationIgnored private var tests: [TranslationProvider: Task<Void, Never>] = [:]

    func isDirty(_ provider: TranslationProvider) -> Bool {
        drafts.credentials(for: provider) != saved.credentials(for: provider)
    }

    /// Whether there is anything stored to clear.
    func hasSaved(_ provider: TranslationProvider) -> Bool {
        saved.credentials(for: provider) != Drafts().credentials(for: provider)
            || (provider == .gemini && saved.gemini.keychainReadFailed)
    }

    /// The ADC file is external to the editable Vertex settings. Check it
    /// off the main actor when testing or starting a session.
    func draftError(_ provider: TranslationProvider) -> String? {
        let credentials = drafts.credentials(for: provider)
        if case .gemini(let value) = credentials, value.authMode == .vertexADC { return nil }
        return credentials.validationErrorKey
    }

    func canSave(_ provider: TranslationProvider) -> Bool { draftError(provider) == nil }

    func regionChanged() {
        tests.removeValue(forKey: .qwen)?.cancel()
        notices[.qwen] = nil
    }

    /// Reloads stored credentials, keeping whatever is being edited.
    func load() async {
        let stored = await CredentialStore.inBackground {
            var drafts = Drafts()
            drafts.qwen = CredentialStore.load()
            drafts.doubao = CredentialStore.loadStoredDoubao()
            drafts.gemini = CredentialStore.loadStoredGemini()
            drafts.openai = CredentialStore.loadStoredOpenAI()
            return drafts
        }
        adopt(stored)
        await refreshConfigured()
        isLoaded = true
    }

    func adopt(_ stored: Drafts) {
        var next = drafts
        for provider in TranslationProvider.allCases where !isDirty(provider) {
            next.set(stored.credentials(for: provider))
        }
        // The trained voice shares the Doubao item but is edited with the AI
        // agent, so the stored one always wins.
        next.doubao.cloneSpeakerID = stored.doubao.cloneSpeakerID
        saved = stored
        drafts = next
    }

    func save(_ provider: TranslationProvider) async {
        guard canSave(provider) else { return }
        let credentials = drafts.credentials(for: provider)
        let ok = await CredentialStore.inBackground {
            switch credentials {
            case .qwen(let value): return CredentialStore.save(value)
            case .gemini(let value): return CredentialStore.saveGemini(value)
            case .openai(let value): return CredentialStore.saveOpenAI(value)
            case .doubao(let value):
                return CredentialStore.updateDoubao { item in
                    item.appID = value.appID
                    item.accessToken = value.accessToken
                    item.speakerID = value.speakerID
                }
            }
        }
        if ok { saved.set(credentials) }
        notices[provider] = ok ? .saved : .keychainFailed
        await refreshConfigured()
    }

    func revert(_ provider: TranslationProvider) {
        drafts.set(saved.credentials(for: provider))
    }

    func clear(_ provider: TranslationProvider) async {
        let ok = await CredentialStore.inBackground {
            switch provider {
            case .qwen: CredentialStore.clear()
            case .doubao: CredentialStore.clearDoubao()
            case .gemini: CredentialStore.clearGemini()
            case .openai: CredentialStore.clearOpenAI()
            }
        }
        if ok {
            let empty = Drafts().credentials(for: provider)
            saved.set(empty)
            drafts.set(empty)
        }
        notices[provider] = ok ? .cleared : .keychainFailed
        await refreshConfigured()
    }

    /// Opens a real session with the draft, saved or not, and closes it
    /// without sending audio.
    func test(_ provider: TranslationProvider, region: QwenTranslationClient.Config.Region) {
        tests[provider]?.cancel()
        tests[provider] = nil
        let credentials = drafts.credentials(for: provider)
        if let errorKey = draftError(provider) {
            BridgeLog.socket.error("[settings-test] rejected \(provider.rawValue) credentials: \(errorKey)")
            notices[provider] = .testFailed(t(errorKey))
            return
        }
        notices[provider] = .testing
        tests[provider] = Task {
            let invalid = await Task.detached(priority: .userInitiated) { credentials.validationErrorKey }.value
            guard !Task.isCancelled else { return }
            if let invalid {
                notices[provider] = .testFailed(t(invalid))
                tests[provider] = nil
                return
            }
            let session = TranslationProvider.makeSession(
                credentials: credentials, region: region,
                sourceLanguage: "en", targetLanguage: "zh", wantsAudio: false,
                diagnosticLabel: "settings-test"
            )
            let failure = FailureBox()
            session.onEvent = { event in
                if case .failed(let message) = event.payload { failure.set(message) }
            }
            session.connect()
            let ready = await withTaskCancellationHandler {
                await session.waitUntilReady(timeout: 15)
            } onCancel: {
                session.close()
            }
            session.close()
            guard !Task.isCancelled else { return }
            notices[provider] = ready ? .testPassed
                : .testFailed(failure.message ?? t("settings.provider.test.timeout"))
            tests[provider] = nil
        }
    }

    private func refreshConfigured() async {
        let stored = saved
        let available = await Task.detached(priority: .userInitiated) {
            // An unreadable item is refused at start rather than guessed at.
            Set(TranslationProvider.allCases.filter {
                stored.credentials(for: $0).validationErrorKey == nil
                    && !($0 == .gemini && stored.gemini.keychainReadFailed)
            })
        }.value
        if saved == stored { configured = available }
    }

    /// The failure arrives on the session's own queue.
    private nonisolated final class FailureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func set(_ message: String) { lock.withLock { value = value ?? message } }
        var message: String? { lock.withLock { value } }
    }
}

private extension String {
    nonisolated var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
