import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Verelay

@MainActor @Suite(.serialized)
struct InterfaceStateTests {
    /// Records what the view sees without opening a window or reading credentials.
    @MainActor private final class ObservedState {
        var settings: ProviderSettingsModel?
        var diagnostics: DiagnosticsModel?
        var locale: String?
    }

    private struct Child: View {
        @Environment(\.locale) private var locale
        @State private var draft = ProviderSettingsModel()
        @State private var diagnostics = DiagnosticsModel()
        let snapshot: ObservedState

        var body: some View {
            let _ = capture()
            Text(locale.identifier)
        }

        func capture() {
            snapshot.settings = draft
            snapshot.diagnostics = diagnostics
            snapshot.locale = locale.identifier
        }
    }

    @Test func changingTheEnvironmentLocalePreservesDraftAndDiagnosticsIdentity() throws {
        var localization: LocalizationStore?
        SubtitleModel.withTemporaryDefaults {
            localization = LocalizationStore(defaults: SubtitleModel.defaultsStoreForTesting)
        }
        let store = try #require(localization)
        let snapshot = ObservedState()
        store.language = .chinese
        let host = NSHostingView(rootView: Child(snapshot: snapshot).localized(store))
        _ = host.fittingSize
        let draft = try #require(snapshot.settings)
        let diagnostics = try #require(snapshot.diagnostics)
        draft.drafts.openai.apiKey = "unsaved"
        #expect(snapshot.locale == AppLanguage.chinese.locale.identifier)
        store.language = .english
        host.rootView = Child(snapshot: snapshot).localized(store)
        _ = host.fittingSize
        #expect(snapshot.locale == AppLanguage.english.locale.identifier)
        #expect(snapshot.settings === draft)
        #expect(snapshot.settings?.drafts.openai.apiKey == "unsaved")
        #expect(snapshot.diagnostics === diagnostics)
    }

    @Test func historyMenuFollowsSelectedRecordingEvenWhenLiveModeDiffers() {
        #expect(AppCommands.canToggleSourceText(pane: .history, history: .translate, live: .transcribe))
        #expect(!AppCommands.canToggleSourceText(pane: .history, history: .transcribe, live: .translate))
        #expect(!AppCommands.canToggleSourceText(pane: .history, history: nil, live: .translate))
        #expect(AppCommands.canToggleSourceText(pane: .subtitles, history: nil, live: .translate))
        #expect(!AppCommands.canToggleSourceText(pane: .subtitles, history: .translate, live: .transcribe))
    }

    @Test func bothLanguagesDescribeAllSixCaptureAndModeCombinations() throws {
        for language in AppLanguage.allCases {
            let path = try #require(Bundle.main.path(forResource: language.rawValue, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            var messages = Set<String>()
            for scope in SubtitleModel.CaptureScope.allCases {
                for mode in SubtitleModel.SessionMode.allCases {
                    let key = EmptyState(status: .idle, mode: mode, scope: scope).idleMessageKey
                    let message = bundle.localizedString(forKey: key, value: nil, table: nil)
                    #expect(!message.isEmpty && message != key)
                    messages.insert(message)
                }
            }
            #expect(messages.count == 6)
        }
    }

    @Test func entryCardSharesTheAgentNameWithItsAccessibilityLabel() {
        let entry = SubtitleModel.Entry(direction: .local)
        let view = EntryCard(entry: entry, showsTranslation: true, size: .medium,
                             showsTime: false, showsSource: true, continuesRun: false, measure: 320)
        #expect(view.speakerName == SubtitleModel.Direction.local.label)
        entry.isAgent = true
        #expect(view.speakerName == t("agent.label"))
        #expect(view.speakerName != SubtitleModel.Direction.local.label)
    }
}
