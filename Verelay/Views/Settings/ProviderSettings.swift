import SwiftUI

/// Settings › Services: every translation service on the left, everything
/// about the selected one on the right. Selecting only looks; the service in
/// use changes with its own button.
struct ProviderSettings: View {
    @Bindable var model: SubtitleModel
    @State private var settings = ProviderSettingsModel()
    @State private var selection: TranslationProvider?

    private var shown: TranslationProvider { selection ?? model.provider }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding(get: { shown }, set: { selection = $0 ?? shown })) {
                ForEach(TranslationProvider.allCases) { provider in
                    ProviderRow(provider: provider,
                                isActive: provider == model.provider,
                                isConfigured: settings.isLoaded
                                    ? settings.configured.contains(provider) : nil,
                                isDirty: settings.isDirty(provider))
                        .tag(provider)
                        .accessibilityIdentifier("provider." + provider.rawValue)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(width: 196)

            Divider()

            ProviderDetail(provider: shown, model: model, settings: settings)
                // A fresh form per service: focus and scroll do not carry over.
                .id(shown)
                .disabled(!settings.isLoaded)
        }
        // Every time the tab comes up: the AI agent tab edits the same item.
        .task { await settings.load() }
        .onChange(of: model.region) { _, _ in settings.regionChanged() }
    }
}

private struct ProviderRow: View {
    let provider: TranslationProvider
    let isActive: Bool
    /// nil until the keychain has answered; it may be asking the user first.
    let isConfigured: Bool?
    let isDirty: Bool

    var body: some View {
        HStack(spacing: Theme.spacing8) {
            PlatformIcon(asset: provider.iconAsset, size: 20)
            VStack(alignment: .leading, spacing: Theme.spacing2) {
                HStack(spacing: Theme.spacing6) {
                    Text(provider.shortName).font(.App.body.weight(.medium))
                    if isDirty {
                        Circle().fill(Theme.pending).frame(width: 6, height: 6)
                            .accessibilityLabel(t("settings.provider.unsaved"))
                    }
                }
                Text(status)
                    .font(.App.caption)
                    .foregroundStyle(isActive && isConfigured == false ? Theme.pending : .secondary)
            }
        }
        .padding(.vertical, Theme.spacing4)
        .accessibilityElement(children: .combine)
    }

    private var status: String {
        let configured = switch isConfigured {
        case nil: t("settings.provider.loading")
        case true?: t("settings.provider.configured")
        case false?: t("settings.provider.notConfigured")
        }
        return isActive ? t("settings.provider.active") + " · " + configured : configured
    }
}

private struct ProviderDetail: View {
    let provider: TranslationProvider
    @Bindable var model: SubtitleModel
    @Bindable var settings: ProviderSettingsModel
    @State private var confirmsClear = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    header
                }
                switch provider {
                case .qwen: QwenFields(draft: $settings.drafts.qwen, model: model)
                case .doubao: DoubaoFields(draft: $settings.drafts.doubao)
                case .gemini: GeminiFields(draft: $settings.drafts.gemini)
                case .openai: OpenAIFields(draft: $settings.drafts.openai)
                }
                Section(t("settings.provider.about")) {
                    LabeledContent(t("settings.provider.languages"),
                                   value: t("settings.provider.languages.\(provider.rawValue)"))
                    LabeledContent(t("settings.segmentation.section"),
                                   value: t("settings.segmentation.\(provider.rawValue)"))
                }
            }
            .formStyle(.grouped)

            Divider()
            actions
        }
        .confirmationDialog(t("ux.credentials.clear.title"), isPresented: $confirmsClear,
                            titleVisibility: .visible) {
            Button(t("settings.credentials.clear"), role: .destructive) {
                Task { await settings.clear(provider) }
            }
        } message: {
            Text(t("settings.provider.clear.message", provider.shortName))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.spacing8) {
            HStack(spacing: Theme.spacing12) {
                PlatformIcon(asset: provider.iconAsset, size: 28)
                VStack(alignment: .leading, spacing: Theme.spacing2) {
                    Text(provider.shortName).font(.App.heading)
                    Text(t("settings.provider.\(provider.rawValue)"))
                        .font(.App.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if provider == model.provider {
                    Label(t("settings.provider.active"), systemImage: "checkmark.circle.fill")
                        .font(.App.label).foregroundStyle(Theme.live)
                } else {
                    Button(t("settings.provider.use")) { model.provider = provider }
                        .disabled(model.isRunning)
                        .help(model.isRunning ? t("settings.provider.running") : "")
                        .accessibilityIdentifier("provider.use")
                }
            }
            if let error = settings.draftError(provider), error != provider.missingCredentialsKey {
                Label(t(error), systemImage: "exclamationmark.triangle.fill")
                    .font(.App.caption).foregroundStyle(Theme.pending)
            }
            if !model.supportsCurrentLanguages(provider) {
                Label(t("settings.provider.languages.unsupported"), systemImage: "exclamationmark.triangle.fill")
                    .font(.App.caption).foregroundStyle(Theme.pending)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: Theme.spacing8) {
            Button(t("settings.provider.test")) { settings.test(provider, region: model.region) }
                .disabled(!settings.canSave(provider) || settings.notices[provider] == .testing)
                .accessibilityIdentifier("provider.test")
            notice
            Spacer(minLength: Theme.spacing8)
            if settings.isDirty(provider) {
                Button(t("settings.provider.revert")) { settings.revert(provider) }
            } else {
                Button(t("settings.credentials.clear"), role: .destructive) { confirmsClear = true }
                    .disabled(!settings.hasSaved(provider))
            }
            Button(t("settings.credentials.save")) { Task { await settings.save(provider) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!settings.isDirty(provider) || !settings.canSave(provider))
                .accessibilityIdentifier("provider.save")
        }
        .padding(.horizontal, Theme.spacing20)
        .padding(.vertical, Theme.spacing12)
    }

    @ViewBuilder
    private var notice: some View {
        switch settings.notices[provider] {
        case nil: EmptyView()
        case .testing:
            ProgressView().controlSize(.small).accessibilityLabel(t("settings.provider.testing"))
        case .testPassed: noticeLabel("settings.provider.test.passed", "checkmark.circle.fill", Theme.live)
        case .saved: noticeLabel("settings.credentials.saved", "checkmark.circle.fill", Theme.live)
        case .cleared: noticeLabel("settings.credentials.cleared", "trash", .secondary)
        case .keychainFailed: noticeLabel("settings.credentials.failed", "xmark.circle.fill", Theme.failure)
        case .testFailed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(Theme.failure)
                .font(.App.caption)
                .lineLimit(2)
                .help(message)
                .textSelection(.enabled)
        }
    }

    private func noticeLabel(_ key: String, _ image: String, _ color: Color) -> some View {
        Label(t(key), systemImage: image).foregroundStyle(color).font(.App.caption)
    }
}

// MARK: - fields

private struct QwenFields: View {
    @Binding var draft: CredentialStore.Credentials
    @Bindable var model: SubtitleModel

    var body: some View {
        Section {
            SecureField(t("settings.credentials.apiKey"), text: $draft.apiKey)
            TextField(t("settings.credentials.workspaceID"), text: $draft.workspaceID,
                      prompt: Text(verbatim: "llm-xxxxxxxx"))
                .autocorrectionDisabled()
            Picker(t("settings.translation.region"), selection: $model.region) {
                Text(t("settings.translation.region.beijing"))
                    .tag(QwenTranslationClient.Config.Region.beijing)
                Text(t("settings.translation.region.singapore"))
                    .tag(QwenTranslationClient.Config.Region.singapore)
            }
            .disabled(model.isRunning)
        } header: {
            Text(t("settings.provider.account"))
        } footer: {
            SettingsFooter {
                Text(t("settings.credentials.footer.workspace"))
                Text(t("settings.credentials.footer.keychain"))
                Link(t("settings.credentials.console"),
                     destination: URL(string: "https://bailian.console.aliyun.com/")!)
            }
        }
    }
}

private struct DoubaoFields: View {
    @Binding var draft: CredentialStore.DoubaoCredentials

    var body: some View {
        Section {
            SecureField(t("settings.doubao.accessToken"), text: $draft.accessToken)
            TextField(t("settings.doubao.appID"), text: $draft.appID)
                .autocorrectionDisabled()
        } header: {
            Text(t("settings.provider.account"))
        } footer: {
            SettingsFooter {
                Text(t("settings.doubao.footer.auth"))
                Text(t("settings.credentials.footer.keychain"))
                Link(t("settings.doubao.console"),
                     destination: URL(string: "https://console.volcengine.com/speech/app")!)
            }
        }

        Section {
            TextField(t("settings.doubao.speakerID"), text: $draft.speakerID,
                      prompt: Text(verbatim: DoubaoTranslationClient.defaultSpeakerID))
                .autocorrectionDisabled()
        } header: {
            Text(t("settings.provider.voice"))
        } footer: {
            SettingsFooter { Text(t("settings.doubao.footer.voice")) }
        }
    }
}

private struct GeminiFields: View {
    @Binding var draft: CredentialStore.GeminiCredentials
    @State private var inspection: GoogleADCAuth.Inspection?

    var body: some View {
        Section {
            Picker(t("settings.gemini.authMode"), selection: $draft.authMode) {
                Text(t("settings.gemini.authMode.adc"))
                    .tag(CredentialStore.GeminiCredentials.AuthMode.vertexADC)
                Text(t("settings.gemini.authMode.apiKey"))
                    .tag(CredentialStore.GeminiCredentials.AuthMode.apiKey)
            }
            if CredentialStore.geminiAPIKeyFromEnvironment {
                Label(t("settings.gemini.envOverride"), systemImage: "info.circle")
                    .font(.App.caption).foregroundStyle(.secondary)
            }
            if draft.authMode == .vertexADC {
                TextField(t("settings.gemini.projectID"), text: $draft.projectID)
                    .autocorrectionDisabled()
                if let inspection { adcStatus(inspection) }
            } else {
                SecureField(t("settings.gemini.apiKey"), text: $draft.apiKey)
            }
        } header: {
            Text(t("settings.provider.account"))
        } footer: {
            SettingsFooter {
                if draft.authMode == .vertexADC {
                    Text(t("settings.gemini.footer.adc"))
                } else {
                    Text(t("settings.gemini.footer.apiKeyPrivacy"))
                    Text(t("settings.credentials.footer.keychain"))
                }
            }
        }
        // Reads the local ADC file only while that mode is selected.
        .task(id: [draft.authMode.rawValue, draft.projectID]) {
            guard draft.authMode == .vertexADC else { inspection = nil; return }
            let project = draft.projectID
            let result = await Task.detached(priority: .userInitiated) {
                GoogleADCAuth.inspect(projectOverride: project)
            }.value
            if !Task.isCancelled { inspection = result }
        }

        Section {
            TextField(t("settings.gemini.voiceName"), text: $draft.voiceName,
                      prompt: Text(verbatim: GeminiLiveProtocol.defaultVoiceName))
                .autocorrectionDisabled()
            Toggle(t("settings.gemini.echoTarget"), isOn: $draft.echoTargetLanguage)
        } header: {
            Text(t("settings.provider.voice"))
        } footer: {
            SettingsFooter {
                Text(t("settings.gemini.footer.voice"))
                Text(t("settings.gemini.footer.echo"))
            }
        }
    }

    private func adcStatus(_ info: GoogleADCAuth.Inspection) -> some View {
        Label(info.isUsable
                ? t("settings.gemini.adc.ready", info.resourceProject ?? "")
                : (info.failure?.localizedMessage ?? t("error.noGeminiCredentials")),
              systemImage: info.isUsable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.App.caption)
            .foregroundStyle(info.isUsable ? Theme.live : Theme.pending)
    }
}

private struct OpenAIFields: View {
    @Binding var draft: CredentialStore.OpenAICredentials

    var body: some View {
        Section {
            SecureField(t("settings.credentials.apiKey"), text: $draft.apiKey)
            TextField(t("settings.openai.baseURL"), text: $draft.baseURL,
                      prompt: Text(verbatim: OpenAITranslationClient.defaultBaseURL))
                .autocorrectionDisabled()
        } header: {
            Text(t("settings.provider.account"))
        } footer: {
            SettingsFooter {
                Text(t("settings.openai.footer.baseURL"))
                Text(t("settings.openai.footer.limits"))
                Text(t("settings.credentials.footer.keychain"))
                Link(t("settings.openai.console"),
                     destination: URL(string: "https://platform.openai.com/api-keys")!)
            }
        }
    }
}

/// The caption block under a settings section.
private struct SettingsFooter<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) { content }
            .font(.App.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension TranslationProvider {
    /// The name alone, for lists and sentences.
    var shortName: String { t("settings.provider.\(rawValue).short") }
}
