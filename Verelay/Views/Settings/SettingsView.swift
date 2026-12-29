import SwiftUI

/// Persistent, low-frequency preferences. Session controls live on the
/// subtitle board, where they can be changed without opening Settings.
struct SettingsView: View {
    @Bindable var model: SubtitleModel
    @Bindable var localization: LocalizationStore
    let updater: AppUpdater
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TabView {
            Tab(t("settings.tab.general"), systemImage: "gearshape") {
                GeneralSettings(model: model, localization: localization, updater: updater)
            }
            Tab(t("settings.tab.services"), systemImage: "network") {
                ProviderSettings(model: model)
            }
            Tab(t("settings.tab.voice"), systemImage: "speaker.wave.2") {
                AudioRoutingSettings(model: model)
            }
            Tab(t("settings.tab.translation"), systemImage: "character.bubble") {
                TranslationSettings(model: model)
            }
            Tab(t("agent.title"), systemImage: "person.wave.2") {
                AgentSettings(model: model)
            }
        }
        .frame(width: 740, height: 580)
        .scenePadding(.top)
        .transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }
}

// MARK: - general

private struct GeneralSettings: View {
    @Bindable var model: SubtitleModel
    @Bindable var localization: LocalizationStore
    @Bindable var updater: AppUpdater
    @State private var confirmsDeleteAll = false

    var body: some View {
        Form {
            Section {
                Picker(t("settings.general.language"),
                       selection: $localization.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.endonym).tag(language)
                    }
                }
                .pickerStyle(.inline)
            } header: {
                Text(t("settings.general.appearance"))
            } footer: {
                Text(t("settings.general.language.footer"))
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(t("settings.history.save"), isOn: $model.savesHistory)
                Toggle(t("settings.history.recording"), isOn: $model.savesRecording)
                    .disabled(!model.savesHistory)
                if model.isRunning {
                    Label(
                        t(model.isRecording ? "settings.history.active" : "settings.history.inactive"),
                        systemImage: model.isRecording ? "record.circle" : "stop.circle"
                    )
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
                }
                HStack(spacing: Theme.spacing12) {
                    Button(t("settings.history.reveal")) { revealHistory() }
                        .disabled(model.history.directory == nil)
                    Button(t("settings.history.deleteAll"), role: .destructive) {
                        confirmsDeleteAll = true
                    }
                    .disabled(!model.history.isLoaded
                        || !model.history.records.contains { $0.id != model.activeHistoryID })
                }
            } header: {
                Text(t("settings.history.section"))
            } footer: {
                Text(t("settings.history.footer"))
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(t("settings.updates.automatic"),
                       isOn: $updater.automaticallyChecksForUpdates)
                Button(t("menu.checkForUpdates")) { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            } header: {
                Text(t("settings.updates.section"))
            } footer: {
                Text(t("settings.updates.footer", updater.currentVersion))
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(t("settings.history.deleteAll.title"),
                            isPresented: $confirmsDeleteAll,
                            titleVisibility: .visible) {
            Button(t("settings.history.deleteAll"), role: .destructive) {
                // The session still being written would only be saved again
                // by the next autosave, so it is the one thing left in place.
                model.history.deleteAll(except: model.activeHistoryID)
            }
        } message: {
            Text(t("settings.history.deleteAll.message"))
        }
    }

    private func revealHistory() {
        guard let directory = model.history.directory else { return }
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }
}

// MARK: - translation

private struct TranslationSettings: View {
    @Bindable var model: SubtitleModel

    var body: some View {
        Form {
            Section {
                TextEditor(text: $model.glossaryText)
                    .font(.App.body.monospaced())
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 88)
                    .accessibilityLabel(t("settings.glossary.section"))
            } header: {
                Text(t("settings.glossary.section"))
            } footer: {
                Text(t("settings.glossary.footer"))
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(model.isRunning)

            Section {
                Toggle(t("settings.upload.microphoneGate"), isOn: $model.gatesMicrophoneSilence)
            } header: {
                Text(t("settings.upload.section"))
            } footer: {
                Text(t(model.provider.supportsTextOnlyMode
                       ? "settings.upload.footer"
                       : "settings.upload.footer.alwaysSpeaks"))
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(model.isRunning)
        }
        .formStyle(.grouped)
    }
}
