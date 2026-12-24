import Foundation
import Testing
@testable import Verelay

@MainActor
struct ProviderSettingsModelTests {
    private func stored(token: String = "saved", clone: String = "") -> ProviderSettingsModel.Drafts {
        var drafts = ProviderSettingsModel.Drafts()
        drafts.qwen = .init(apiKey: "key", workspaceID: "llm-1")
        drafts.doubao = .init(appID: "", accessToken: token, cloneSpeakerID: clone)
        return drafts
    }

    @Test func reloadingKeepsUnsavedEditsAndTakesTheTrainedVoice() {
        let settings = ProviderSettingsModel()
        settings.adopt(stored())
        settings.drafts.doubao.accessToken = "typing"
        #expect(settings.isDirty(.doubao) && !settings.isDirty(.qwen))

        // The AI agent tab stored a trained voice in the same item meanwhile.
        settings.adopt(stored(clone: "S_new"))
        #expect(settings.drafts.doubao.accessToken == "typing")
        #expect(settings.drafts.doubao.cloneSpeakerID == "S_new")

        settings.revert(.doubao)
        #expect(settings.drafts.doubao.accessToken == "saved")
        #expect(!settings.isDirty(.doubao))
    }

    @Test func savingNeedsTheRequiredFieldsOnly() {
        let settings = ProviderSettingsModel()
        #expect(!settings.canSave(.qwen) && !settings.canSave(.doubao))
        settings.drafts.doubao.accessToken = "  "
        #expect(!settings.canSave(.doubao))
        settings.drafts.doubao.accessToken = "key"
        #expect(settings.canSave(.doubao))
        #expect(settings.canSave(.gemini))
        settings.drafts.gemini.authMode = .apiKey
        #expect(!settings.canSave(.gemini))
    }
}
