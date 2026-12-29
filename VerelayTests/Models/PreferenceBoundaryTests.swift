import Foundation
import Testing
@testable import Verelay

@MainActor @Suite(.serialized)
struct PreferenceBoundaryTests {
    @Test func volumeHistoryFollowsTheChannelAcrossWindowsAndSliderChanges() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            let channels: [ReferenceWritableKeyPath<SubtitleModel, Double>] = [
                \.remoteOriginalVolume, \.remoteTranslationVolume, \.localOriginalVolume, \.localTranslationVolume,
            ]
            let gains: [Double] = [0.1, 0.35, 1.6, 0.5]
            for (channel, gain) in zip(channels, gains) {
                model[keyPath: channel] = gain
                model.toggleMute(channel)
                #expect(model[keyPath: channel] == 0)
            }
            for (channel, gain) in zip(channels, gains).reversed() {
                model.toggleMute(channel)
                #expect(model[keyPath: channel] == gain)
                model[keyPath: channel] = 0.2
                model[keyPath: channel] = 0
                model.toggleMute(channel)
                #expect(model[keyPath: channel] == 0.2)
            }
        }
    }

    @Test func holdIsReleasedOnlyAfterItsLastSource() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.beginForTesting(preserveTranscript: false)
            model.installLocalPlayerForTesting(TranslationPlayer(manualRendering: true))
            model.setHoldsOriginal(true, source: .button)
            model.setHoldsOriginal(true, source: .shortcut)
            model.setHoldsOriginal(false, source: .button)
            #expect(model.holdsOriginal)
            model.setHoldsOriginal(true, source: .accessibility)
            model.holdShortcut = .off
            #expect(model.holdsOriginal && model.accessibilityHoldsOriginal)
            model.setHoldsOriginal(false, source: .accessibility)
            #expect(!model.holdsOriginal)
            model.setHoldsOriginal(true, source: .shortcut)
            model.stop()
            #expect(!model.holdsOriginal && !model.canHoldOriginal)
        }
    }

    @Test func microphoneWarningUsesTheActualDefaultAndActiveOutputLanes() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            let loop = AudioInputDevice(id: 7, name: "BlackHole", uid: "virtual", hasOutputStreams: true)
            let mic = AudioInputDevice(id: 8, name: "USB", uid: "mic", hasOutputStreams: true)
            let output = AudioOutputDevice(id: 7, name: "BlackHole", uid: "virtual", hasInputStreams: true)
            let speakers = AudioOutputDevice(id: 9, name: "Speakers", uid: "speakers", hasInputStreams: false)
            @MainActor func warns(_ input: AudioInputDevice, _ remote: AudioOutputDevice) -> Bool {
                model.feedbackRisk(inputs: [loop, mic], outputs: [output, speakers],
                                   defaultInput: input, defaultOutput: remote)
            }
            model.scope = .both
            model.localTranslationVolume = 0
            model.remoteTranslationVolume = 0
            #expect(!warns(mic, output))
            #expect(!warns(loop, speakers))
            #expect(warns(loop, output))
            model.scope = .localOnly
            #expect(!warns(loop, output))
            model.outputDeviceUID = "virtual"
            #expect(warns(loop, speakers))
            model.inputDeviceUID = "mic"
            #expect(!warns(loop, speakers))
            model.scope = .remoteOnly
            #expect(!warns(loop, output))
        }
    }

    @Test func languageChoiceSurvivesRelaunchAndOnlyTheCapturedLanguagesMatter() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.mode = .transcribe
            model.myLanguage = "zh"
            model.theirLanguage = "zh"
            let restored = SubtitleModel()
            #expect(restored.mode == .transcribe)
            #expect(restored.theirLanguage == "zh" && restored.myLanguage == "zh")
            model.theirLanguage = "ru"
            model.scope = .localOnly
            #expect(model.supportsCurrentLanguages(.doubao))
            model.scope = .remoteOnly
            #expect(!model.supportsCurrentLanguages(.doubao))
            #expect(model.supportsCurrentLanguages(.qwen))
            model.scope = .both
            #expect(!model.supportsCurrentLanguages(.doubao))
            model.mode = .translate
            model.scope = .localOnly
            #expect(!model.supportsCurrentLanguages(.doubao))
        }
    }

    @Test func draftsAreValidatedBeforeSavingTestingOrReplacingAnActiveSetup() {
        let settings = ProviderSettingsModel()
        settings.drafts.qwen = .init(apiKey: "example", workspaceID: "llm-123:443")
        #expect(!settings.canSave(.qwen))
        settings.test(.qwen, region: .beijing)
        #expect(settings.notices[.qwen] == .testFailed(t("error.invalidWorkspaceID")))
        settings.regionChanged()
        #expect(settings.notices[.qwen] == nil)
        settings.drafts.openai = .init(apiKey: "example", baseURL: "gateway.example/v1")
        #expect(!settings.canSave(.openai))
        settings.test(.openai, region: .beijing)
        #expect(settings.notices[.openai] == .testFailed(t("error.invalidOpenAIBaseURL")))
        settings.drafts.openai.baseURL = "https://gateway.example/v1"
        #expect(settings.canSave(.openai))
        #expect(settings.notices[.openai] == nil)
    }

    @Test func malformedGatewayDoesNotEraseTheOldBoard() async throws {
        var subject: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .openai
            model.savesHistory = false
            model.scope = .localOnly
            model.beginForTesting(scope: .localOnly, preserveTranscript: false)
            model.ingestForTesting(.transcriptComplete("previous"), from: .local, scope: .localOnly)
            model.stop()
            subject = model
        }
        let model = try #require(subject)
        let board = try #require(model.boardRecord)
        model.loadCredentialsForTesting = { _ in .openai(.init(apiKey: "k", baseURL: "missing-scheme")) }
        model.onAudioSessionStartForTesting = { Issue.record("Capture should not have started") }
        model.start()
        defer { model.stop() }
        for _ in 0..<300 where model.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.status == .failed(t("error.invalidOpenAIBaseURL")))
        #expect(!model.isRunning)
        #expect(model.boardRecord == board)
    }

    @Test func filterChangesCannotDeliverPendingLogLinesTwice() async throws {
        let store = LogStore.shared
        let initial = store.onAppend
        defer { store.onAppend = initial }
        let model = LogModel()
        let identifier = UUID().uuidString
        store.append(category: .call, level: .error, message: identifier)
        model.minimumLevel = .error
        try #require(model.lines.count { $0.message == identifier } == 1)
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.lines.count { $0.message == identifier } == 1)
    }
}
