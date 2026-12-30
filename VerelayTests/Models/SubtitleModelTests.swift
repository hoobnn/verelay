//
//  SubtitleModelTests.swift
//  VerelayTests
//
//  Created by haobin on 2026/9/20.
//

import AVFoundation
import Foundation
import Observation
import Testing
@testable import Verelay

struct TranslationVoiceConfigTests {
    private func config(
        wantsAudio: Bool,
        voice: TranslationVoice
    ) -> QwenTranslationClient.Config {
        .init(apiKey: "test", workspaceID: "test", targetLanguage: "zh",
              sourceLanguage: "en", wantsAudio: wantsAudio, voice: voice)
    }

    @Test func selectedAppCloneKeepsQwen38AndPerReplyVoice() {
        let selected = config(wantsAudio: true, voice: .cloneEachReply)
        let session = selected.sessionUpdate
        #expect(selected.modelID == QwenTranslationClient.model)
        #expect(session["output_modalities"] as? [String] == ["text", "audio"])
        #expect(session["modalities"] == nil)
        #expect(session["turn_detection"] == nil)
        #expect(session["input_audio_transcription"] == nil)
        let audio = session["audio"] as? [String: Any]
        #expect((audio?["output"] as? [String: String])?["voice"] == "default")
        #expect(session["enable_voice_clone"] as? Bool == true)
        #expect(session["voice"] as? String == "default")
        #expect((session["voice_clone_options"] as? [String: String])?["frequency"]
                == "always")
    }

    @Test func localCloneRunsOnceAndTextOnlyKeepsTheCurrentModel() {
        let local = config(wantsAudio: true, voice: .cloneOnce)
        #expect((local.sessionUpdate["voice_clone_options"] as? [String: String])?["frequency"]
                == "once")

        let textOnly = config(wantsAudio: false, voice: .cloneOnce)
        #expect(textOnly.modelID == QwenTranslationClient.model)
        #expect(textOnly.sessionUpdate["enable_voice_clone"] == nil)
        #expect(textOnly.sessionUpdate["output_modalities"] as? [String] == ["text"])
    }
}

/// q3.8 streams both the transcript and the translation as true deltas
/// (`.transcriptDelta` / `.translationDelta`); the snapshot events
/// `.transcript` / `.translation` belong to the older models and replace
/// rather than append (see docs/technical/translation.md). Confusing the two silently
/// doubles every subtitle, which is why the utterance state machine is worth
/// pinning down.
@MainActor
struct SubtitleEntryTests {

    @Test func longCallsKeepOnlyABoundedRenderedWorkingSet() {
        let model = SubtitleModel()
        for index in 0..<600 {
            model.ingestForTesting(.translationComplete("line-\(index)"))
        }

        #expect(model.entryCount == 600)
        #expect(model.entries.count == 500)
        #expect(model.visibleEntries.count == 250)
        #expect(model.transcriptText.contains("line-0"))
        #expect(model.transcriptText.contains("line-599"))
    }

    /// An utterance holds two empty strings between the event that opens it
    /// and the first text that fills it, and a turn that recognises nothing
    /// holds them until it is sealed. `seal` drops the ones that stayed
    /// empty, so what the board has to skip is the *open* one — on a
    /// two-sided call, one per direction, each drawing a bare rail and its
    /// own gap ahead of that side's next sentence.
    @Test func aTurnWithNoTextYetIsNotDrawn() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("你好"), from: .remote)
        // Opens our side's entry without giving it any text, which is the
        // state a turn sits in while the far end is still speaking.
        model.ingestForTesting(.translationDelta(""), from: .local)

        #expect(model.entries.count == 2)
        #expect(model.visibleEntries.count == 1)
        #expect(model.visibleEntries.map(\.entry.translation) == ["你好"])
    }

    /// Dropping the blanks moves who sits above whom, so the speaker label's
    /// run grouping has to be read off the drawn rows rather than off each
    /// entry's raw neighbour. Two of our turns with only an open, textless
    /// turn between them are one run on screen, and the second must not
    /// repeat the label.
    @Test func aBlankBetweenTwoTurnsDoesNotSplitTheirRun() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("first"), from: .local)
        model.ingestForTesting(.translationDelta(""), from: .remote)
        model.ingestForTesting(.translationComplete("second"), from: .local)

        let rows = model.visibleEntries
        #expect(rows.count == 2)
        #expect(rows[0].continuesRun == false)
        #expect(rows[1].continuesRun == true)
        #expect(rows[1].startsNewSpeaker == false)
    }

    /// The first row on the board starts no *new* speaker's run, so it takes
    /// no leading gap — the flag is not simply `!continuesRun`.
    @Test func theFirstRowStartsNoNewSpeaker() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("opening"), from: .remote)
        model.ingestForTesting(.translationComplete("reply"), from: .local)

        let rows = model.visibleEntries
        #expect(rows[0].startsNewSpeaker == false)
        #expect(rows[1].startsNewSpeaker == true)
    }

    /// The board's row list must not depend on the text inside the rows: a
    /// streamed word belongs to the one card it lands in. If the board read
    /// every turn's text, each delta would rebuild and diff the whole board.
    /// Only a turn's first visible character is the board's business.
    @Test func streamedTextReachesTheBoardOnlyWhenATurnAppears() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("earlier"), from: .remote)
        model.ingestForTesting(.translationDelta(" "), from: .local)

        func boardInvalidated(by change: () -> Void) -> Bool {
            let invalidated = LockedBox(false)
            withObservationTracking {
                _ = model.visibleEntries
                _ = model.entryCount
            } onChange: { invalidated.withLock { $0 = true } }
            change()
            return invalidated.current
        }

        #expect(boardInvalidated { model.ingestForTesting(.translationDelta("Hi"), from: .local) })
        #expect(!boardInvalidated { model.ingestForTesting(.translationDelta(" there"), from: .local) })
    }

    @Test func whitespaceUtterancesDoNotLeaveRailsCountsOrCopiedHeaders() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete(" \n\t\u{200B}\u{FEFF}"), from: .local)
        model.ingestForTesting(.translationDelta("　\n"), from: .local)
        #expect(model.visibleEntries.isEmpty)
        #expect(model.entryCount == 0)
        #expect(model.transcriptText.isEmpty)
        model.ingestForTesting(.translationDelta("Hello"), from: .local)
        #expect(model.visibleEntries.count == 1)
        #expect(model.entryCount == 1)
        #expect(model.visibleEntries[0].continuesRun == false)
    }

    @Test func whitespaceTranslationDoesNotHideReadableSource() {
        let entry = SubtitleModel.Entry(direction: .remote, transcript: "你好", translation: " \n")
        #expect(entry.hasTranscript)
        #expect(!entry.hasTranslation)
        #expect(!entry.isEmpty)
    }

    @Test func snapshotsReplaceRatherThanAppend() {
        let model = SubtitleModel()
        model.ingestForTesting(.translation("你好"))
        model.ingestForTesting(.translation("你好，请讲"))

        #expect(model.entries.count == 1)
        #expect(model.entries[0].translation == "你好，请讲")
    }

    @Test func deltasAppend() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationDelta("Hello"))
        model.ingestForTesting(.translationDelta(", please go ahead"))

        #expect(model.entries[0].translation == "Hello, please go ahead")
    }

    @Test func transcriptDeltasAppend() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptDelta("你好"))
        model.ingestForTesting(.transcriptDelta("，请讲"))

        #expect(model.entries.count == 1)
        #expect(model.entries[0].transcript == "你好，请讲")
    }

    /// The whole reason each utterance is sealed: with q3.8 both streams are
    /// deltas, so a missed seal would append the next utterance onto this one.
    @Test func transcriptDeltasDoNotBleedAcrossUtterances() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptDelta("第一句"))
        model.ingestForTesting(.translationComplete("First"))
        model.ingestForTesting(.transcriptDelta("第二句"))

        #expect(model.entries.count == 2)
        #expect(model.entries[0].transcript == "第一句")
        #expect(model.entries[1].transcript == "第二句")
    }

    @Test func completionStartsANewUtterance() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcript("第一句"))
        model.ingestForTesting(.translationComplete("First"))
        model.ingestForTesting(.transcript("第二句"))

        #expect(model.entries.count == 2)
        #expect(model.entries[0].isComplete)
        #expect(model.entries[0].transcript == "第一句")
        #expect(!model.entries[1].isComplete)
        #expect(model.entries[1].transcript == "第二句")
    }

    /// `session.finished` arrives after the last utterance is already sealed;
    /// it must not leave an empty card behind.
    @Test func finishingTwiceLeavesNoEmptyEntry() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("Done"))
        model.ingestForTesting(.finished)

        #expect(model.entries.count == 1)
        #expect(model.entries[0].translation == "Done")
    }

    @Test func emptyCompletionIsDiscarded() {
        let model = SubtitleModel()
        model.ingestForTesting(.finished)

        #expect(model.entries.isEmpty)
    }
}

/// Both directions share one timeline, so the open utterance for a side is not
/// necessarily the last card on the board — the far end can start talking while
/// our own sentence is still streaming. Every one of these would pass with a
/// single-direction state machine and produce a board where the two speakers'
/// words are merged into each other.
@MainActor
struct BidirectionalEntryTests {

    @Test func eachDirectionGetsItsOwnEntry() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationDelta("Hello"), from: .remote)
        model.ingestForTesting(.translationDelta("你好"), from: .local)

        #expect(model.entries.count == 2)
        #expect(model.entries[0].direction == .remote)
        #expect(model.entries[0].translation == "Hello")
        #expect(model.entries[1].direction == .local)
        #expect(model.entries[1].translation == "你好")
    }

    /// The interleaving case: a delta from one side must reach that side's own
    /// open entry, not whichever card happens to be last.
    @Test func interleavedDeltasStayInTheirOwnEntry() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationDelta("How"), from: .remote)
        model.ingestForTesting(.translationDelta("我"), from: .local)
        model.ingestForTesting(.translationDelta(" are you"), from: .remote)
        model.ingestForTesting(.translationDelta("很好"), from: .local)

        #expect(model.entries.count == 2)
        #expect(model.entries[0].translation == "How are you")
        #expect(model.entries[1].translation == "我很好")
    }

    /// Sealing one side must leave the other side's in-progress utterance open.
    @Test func sealingOneDirectionLeavesTheOtherOpen() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationDelta("Hi"), from: .remote)
        model.ingestForTesting(.translationDelta("你"), from: .local)
        model.ingestForTesting(.translationComplete("Hi there"), from: .remote)
        model.ingestForTesting(.translationDelta("好"), from: .local)

        #expect(model.entries.count == 2)
        #expect(model.entries[0].isComplete)
        #expect(model.entries[0].translation == "Hi there")
        #expect(!model.entries[1].isComplete)
        #expect(model.entries[1].translation == "你好")
    }

    /// `.finished` from one socket must not seal the other socket's utterance:
    /// the two sessions end independently.
    @Test func finishSealsOnlyItsOwnDirection() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationDelta("Bye"), from: .remote)
        model.ingestForTesting(.translationDelta("再见"), from: .local)
        model.ingestForTesting(.finished, from: .remote)

        #expect(model.entries.count == 2)
        #expect(model.entries[0].isComplete)
        #expect(!model.entries[1].isComplete)
    }

    /// After both sides seal, each starts a fresh card rather than reopening
    /// the other's.
    @Test func newUtteranceAfterBothSealed() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("One"), from: .remote)
        model.ingestForTesting(.translationComplete("一"), from: .local)
        model.ingestForTesting(.translationDelta("Two"), from: .remote)

        #expect(model.entries.count == 3)
        #expect(model.entries[2].direction == .remote)
        #expect(!model.entries[2].isComplete)
    }
}

/// Transcription runs the same pipeline with the target language dropped, so
/// what has to be pinned down is what *changes* when no translation arrives:
/// nothing seals the utterance unless the transcript does it.
@MainActor
struct TranscriptionModeTests {

    /// The whole reason `transcriptComplete` seals while transcribing. Without
    /// it no event ever closes the card, and every later utterance from that
    /// side appends onto the first one.
    @Test func transcriptCompletionSealsTheUtterance() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptDelta("第一句"), mode: .transcribe)
        model.ingestForTesting(.transcriptComplete("第一句"), mode: .transcribe)
        model.ingestForTesting(.transcriptDelta("第二句"), mode: .transcribe)

        #expect(model.entries.count == 2)
        #expect(model.entries[0].isComplete)
        #expect(model.entries[0].transcript == "第一句")
        #expect(!model.entries[1].isComplete)
        #expect(model.entries[1].transcript == "第二句")
    }

    /// The mirror of the rule above: while translating, `transcriptComplete`
    /// arrives *before* the translation, so sealing on it would strand every
    /// translation in a card of its own with no source text.
    @Test func transcriptCompletionDoesNotSealWhileTranslating() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptComplete("Hello"), mode: .translate)
        model.ingestForTesting(.translationComplete("你好"), mode: .translate)

        #expect(model.entries.count == 1)
        #expect(model.entries[0].transcript == "Hello")
        #expect(model.entries[0].translation == "你好")
        #expect(model.entries[0].isComplete)
    }

    /// Both sides are transcribed, and they interleave on one timeline exactly
    /// as they do when translating.
    @Test func bothDirectionsAreTranscribedIndependently() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptDelta("Hello"), from: .remote, mode: .transcribe)
        model.ingestForTesting(.transcriptDelta("你好"), from: .local, mode: .transcribe)
        model.ingestForTesting(.transcriptComplete("Hello"), from: .remote, mode: .transcribe)
        model.ingestForTesting(.transcriptDelta("，请讲"), from: .local, mode: .transcribe)

        #expect(model.entries.count == 2)
        #expect(model.entries[0].direction == .remote)
        #expect(model.entries[0].isComplete)
        #expect(model.entries[1].direction == .local)
        #expect(!model.entries[1].isComplete)
        #expect(model.entries[1].transcript == "你好，请讲")
    }

    /// Nothing fills the translation field, so a transcribed board copies as
    /// one line per utterance rather than leaving blank gaps.
    @Test func transcribedEntriesCarryNoTranslation() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptComplete("Hello"), mode: .transcribe)

        #expect(model.entries[0].translation.isEmpty)
        #expect(model.transcriptText.contains("Hello"))
    }
}

/// Transcription has nothing to translate into, so the preconditions and the
/// derived switches that exist to protect translation have to stand down.
@MainActor
@Suite(.serialized)
struct TranscriptionModeSettingsTests {

    private func withIsolatedDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    /// A call between two speakers of one language is the ordinary case for
    /// transcription, and the pair must be allowed to say so.
    @Test func bothSidesMaySpeakTheSameLanguageWhenTranscribing() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.mode = .transcribe
            model.theirLanguage = model.myLanguage

            #expect(model.myLanguage == model.theirLanguage)
            #expect(model.hasUsableLanguagePair)
        }
    }

    /// The collision rule still protects translation, which cannot run on a
    /// pair that does not differ.
    @Test func translatingStillRefusesACollapsedPair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.mode = .translate
            model.theirLanguage = model.myLanguage

            #expect(model.myLanguage != model.theirLanguage)
            #expect(model.hasUsableLanguagePair)
        }
    }

    /// Switching to transcription must not quietly discard the pair: it is
    /// still pinning ASR, and it is still there on the way back.
    @Test func thePairSurvivesAModeSwitch() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.myLanguage = "ja"
            model.theirLanguage = "ko"
            model.mode = .transcribe

            #expect(model.myLanguage == "ja")
            #expect(model.theirLanguage == "ko")

            model.mode = .translate
            #expect(model.myLanguage == "ja")
            #expect(model.theirLanguage == "ko")
        }
    }

    /// There is no translation to speak, so a device chosen for translation
    /// must not cause speech while transcribing — and must not be forgotten
    /// either.
    @Test func transcriptionNeverSpeaks() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.outputDeviceUID = "BlackHole2ch_UID"
            #expect(model.speaksTranslation)

            model.mode = .transcribe
            #expect(!model.speaksTranslation)
            #expect(model.outputDeviceUID == "BlackHole2ch_UID")

            model.mode = .translate
            #expect(model.speaksTranslation)
        }
    }

    /// Transcription permits a pair translation cannot run on, so the return
    /// trip has to repair it — otherwise Start fails with an error the user
    /// cannot clear without tripping the collision rule on the way.
    @Test func returningToTranslationRepairsACollapsedPair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.mode = .transcribe
            model.myLanguage = "ja"
            model.theirLanguage = "ja"
            #expect(model.hasUsableLanguagePair)

            model.mode = .translate

            #expect(model.myLanguage == "ja")
            #expect(model.myLanguage != model.theirLanguage)
            #expect(model.hasUsableLanguagePair)
        }
    }

    @Test func theModeSurvivesANewModel() {
        withIsolatedDefaults {
            let first = SubtitleModel()
            first.mode = .transcribe

            #expect(SubtitleModel().mode == .transcribe)
        }
    }

    @Test func aFreshInstallDefaultsToTranslating() {
        withIsolatedDefaults {
            #expect(SubtitleModel().mode == .translate)
        }
    }
}

/// Capturing one side is not the two-sided pipeline with a socket switched
/// off: only the tap needs a call, so the microphone alone changes what the
/// session waits for and what the status can ever say.
@MainActor
@Suite(.serialized)
struct CaptureScopeTests {

    private func withIsolatedDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    @Test func bothSidesAreCapturedByDefault() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            #expect(model.scope == .both)
            #expect(model.scope.captures(.remote))
            #expect(model.scope.captures(.local))
        }
    }

    @Test func eachScopeCapturesOnlyItsOwnSides() {
        #expect(SubtitleModel.CaptureScope.remoteOnly.captures(.remote))
        #expect(!SubtitleModel.CaptureScope.remoteOnly.captures(.local))
        #expect(SubtitleModel.CaptureScope.localOnly.captures(.local))
        #expect(!SubtitleModel.CaptureScope.localOnly.captures(.remote))
    }

    /// The distinction the whole feature turns on: a tap needs a call, a
    /// microphone does not.
    @Test func onlyTheMicrophoneRunsWithoutACall() {
        #expect(SubtitleModel.CaptureScope.both.needsCall)
        #expect(SubtitleModel.CaptureScope.remoteOnly.needsCall)
        #expect(!SubtitleModel.CaptureScope.localOnly.needsCall)
    }

    /// Nothing of ours is captured, so there is nothing of ours to synthesise
    /// — but the device the user chose is not thrown away.
    @Test func capturingTheFarEndAloneNeverSpeaks() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.outputDeviceUID = "BlackHole2ch_UID"
            #expect(model.speaksTranslation)

            model.scope = .remoteOnly
            #expect(!model.speaksTranslation)
            #expect(model.outputDeviceUID == "BlackHole2ch_UID")

            model.scope = .both
            #expect(model.speaksTranslation)
        }
    }

    /// Our own side is captured here, so the choice to speak still stands.
    @Test func capturingOurOwnSideAloneStillSpeaks() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.outputDeviceUID = "BlackHole2ch_UID"
            model.scope = .localOnly

            #expect(model.speaksTranslation)
        }
    }

    @Test func theScopeSurvivesANewModel() {
        withIsolatedDefaults {
            SubtitleModel().scope = .localOnly
            #expect(SubtitleModel().scope == .localOnly)
        }
    }

    /// The scope is orthogonal to the mode: either combination is legal and
    /// neither rewrites the other.
    @Test func scopeAndModeAreIndependent() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.scope = .localOnly
            model.mode = .transcribe

            #expect(model.scope == .localOnly)
            #expect(model.mode == .transcribe)
            #expect(!model.speaksTranslation)
        }
    }

    /// The bug this guards: `sessionReady` used to announce "waiting for a
    /// call" unconditionally. Capturing our own side alone never gets a call,
    /// so that status would have stayed on screen for the whole session while
    /// audio was in fact flowing.
    @Test func theMicrophoneAloneRunsAsSoonAsTheSocketIsUp() {
        let model = SubtitleModel()
        model.beginForTesting(scope: .localOnly)
        model.ingestForTesting(.sessionReady, from: .local, scope: .localOnly)

        #expect(model.status == .running)
    }

    /// The tap does wait, and must go on saying so.
    @Test func aTappedSessionStillWaitsForTheCall() {
        let model = SubtitleModel()
        model.beginForTesting(scope: .both)
        model.ingestForTesting(.sessionReady, scope: .both)

        #expect(model.status == .waitingForCall)
    }

    /// An idle call-state arriving from the monitor must not knock a
    /// microphone-only session back into waiting either.
    @Test func anIdleCallDoesNotStallTheMicrophoneAlone() {
        let model = SubtitleModel()
        model.beginForTesting(scope: .localOnly)
        model.applyForTesting(callState: .idle)

        #expect(model.status == .running)
    }

    @Test func anIdleCallStillStallsATappedSession() {
        let model = SubtitleModel()
        model.beginForTesting(scope: .remoteOnly)
        model.applyForTesting(callState: .idle)

        #expect(model.status == .waitingForCall)
    }

    /// A single-sided scope still translates between two languages — the
    /// source and the target are both needed, so the pair rule is unchanged.
    @Test func translatingOneSideStillNeedsTwoLanguages() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.scope = .remoteOnly
            model.theirLanguage = model.myLanguage

            #expect(model.myLanguage != model.theirLanguage)
            #expect(model.hasUsableLanguagePair)
        }
    }
}

/// The language pair is now the app's entire setup, so the invariants that
/// used to be spread across toggles live on it instead.
// Serialized: these swap the shared defaults store, so running two of
// them at once would leave each reading the other's suite.
@MainActor
@Suite(.serialized)
struct LanguagePairTests {

    /// The app under test shares its defaults domain with the real app on this
    /// machine, so a case that sets a language would otherwise leave the
    /// developer's own copy holding it. Each runs against a throwaway suite.
    private func withIsolatedDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    @Test func defaultsAreAUsablePair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            // Whatever an existing install stored — including the empty string the
            // retired auto-detect option used to write — the pair must come up
            // usable, since there is no longer a switch to turn the second
            // direction off if it does not.
            #expect(!model.myLanguage.isEmpty)
            #expect(!model.theirLanguage.isEmpty)
            #expect(model.hasUsableLanguagePair)
        }
    }

    /// Assigning one side the other's language cannot collapse the pair: the
    /// setters swap instead, so `hasUsableLanguagePair` stays true. The guard
    /// itself remains as the last line of defence for a pair restored from
    /// defaults written by an older build.
    @Test func thePairCannotCollapseThroughTheSetters() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.theirLanguage = model.myLanguage

            #expect(model.hasUsableLanguagePair)
            #expect(model.myLanguage != model.theirLanguage)
        }
    }

    /// Speech is derived from the device choice rather than stored separately,
    /// so the two can never disagree.
    @Test func speechFollowsTheChosenDevice() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.outputDeviceUID = ""
            #expect(!model.speaksTranslation)

            model.outputDeviceUID = "SomeLoopbackUID"
            #expect(model.speaksTranslation)
        }
    }
}

/// Choosing the language the other side already holds swaps the pair instead of
/// collapsing it. Without this the UI can reach a state the session refuses to
/// start from, with nothing on screen explaining why.
// Serialized: these swap the shared defaults store, so running two of
// them at once would leave each reading the other's suite.
@MainActor
@Suite(.serialized)
struct LanguageSwapTests {

    /// The app under test shares its defaults domain with the real app on this
    /// machine, so a case that sets a language would otherwise leave the
    /// developer's own copy holding it. Each runs against a throwaway suite.
    private func withIsolatedDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    @Test func choosingTheirLanguageForMyselfSwapsThePair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.myLanguage = "zh"
            model.theirLanguage = "ja"

            model.myLanguage = "ja"

            #expect(model.myLanguage == "ja")
            #expect(model.theirLanguage == "zh")
            #expect(model.hasUsableLanguagePair)
        }
    }

    @Test func choosingMyLanguageForThemSwapsThePair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.myLanguage = "zh"
            model.theirLanguage = "ja"

            model.theirLanguage = "zh"

            #expect(model.theirLanguage == "zh")
            #expect(model.myLanguage == "ja")
            #expect(model.hasUsableLanguagePair)
        }
    }

    /// The swap button in the header goes through `swapLanguages()`, which
    /// suspends the collapse guard — done as two plain assignments the
    /// intermediate state collides and the guard rewrites the result.
    @Test func explicitSwapKeepsBothLanguages() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.myLanguage = "zh"
            model.theirLanguage = "en"

            model.swapLanguages()

            #expect(model.myLanguage == "en")
            #expect(model.theirLanguage == "zh")
        }
    }

    /// Swapping a non-default pair must not quietly pull either side towards
    /// the default one.
    @Test func swapIsSymmetricForAnyPair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.myLanguage = "ja"
            model.theirLanguage = "ko"

            model.swapLanguages()

            #expect(model.myLanguage == "ko")
            #expect(model.theirLanguage == "ja")
        }
    }

    /// Swapping twice is the identity — the guard must not leak a rewrite into
    /// either half of the round trip.
    @Test func swappingTwiceRestoresTheOriginalPair() {
        withIsolatedDefaults {
            let model = SubtitleModel()
            model.myLanguage = "fr"
            model.theirLanguage = "de"

            model.swapLanguages()
            model.swapLanguages()

            #expect(model.myLanguage == "fr")
            #expect(model.theirLanguage == "de")
        }
    }
}

/// The pair is a stored preference, so the contract is not only that a setter
/// works but that what it wrote is what the next launch reads back. These
/// exercise the defaults round trip, which is where the pair was being lost.
// Serialized: these swap the shared defaults store, so running two of
// them at once would leave each reading the other's suite.
@MainActor
@Suite(.serialized)
struct LanguagePersistenceTests {

    /// The app under test shares its defaults domain with the real app on this
    /// machine, so writing the live preferences would leave the developer's own
    /// copy holding whatever the last case picked. Every case runs against a
    /// throwaway suite instead.
    private func withRestoredDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    /// The bug this covers: the pair was written to defaults, so a launch
    /// faithfully restored whatever the last edit left behind — including a
    /// pair the user never chose.
    @Test func aChosenPairSurvivesANewModel() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.myLanguage = "zh"
            first.theirLanguage = "en"

            let second = SubtitleModel()
            #expect(second.myLanguage == "zh")
            #expect(second.theirLanguage == "en")
        }
    }

    @Test func aNonDefaultPairAlsoSurvives() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.myLanguage = "ja"
            first.theirLanguage = "ko"

            let second = SubtitleModel()
            #expect(second.myLanguage == "ja")
            #expect(second.theirLanguage == "ko")
        }
    }

    /// A swap is an edit like any other and has to outlive the launch too.
    @Test func aSwappedPairSurvives() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.myLanguage = "zh"
            first.theirLanguage = "en"
            first.swapLanguages()

            let second = SubtitleModel()
            #expect(second.myLanguage == "en")
            #expect(second.theirLanguage == "zh")
        }
    }

    /// The recovery path for an install whose stored pair is wrong: reset puts
    /// both sides back at once, which picking them one at a time cannot do
    /// because the half-edited state trips the collapse guard.
    @Test func resetRestoresTheDefaultPairAndPersistsIt() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.myLanguage = "ja"
            first.theirLanguage = "ko"

            first.resetLanguagesToDefault()
            #expect(first.myLanguage == "zh")
            #expect(first.theirLanguage == "en")
            #expect(first.usesDefaultLanguagePair)

            let second = SubtitleModel()
            #expect(second.myLanguage == "zh")
            #expect(second.theirLanguage == "en")
        }
    }

    /// Exactly the state the reported install was stuck in: "I speak Japanese,
    /// they speak Chinese". Reset has to reach zh/en from there in one step.
    @Test func resetRecoversTheReportedStuckPair() {
        withRestoredDefaults {
            SubtitleModel.defaultsStoreForTesting.set("ja", forKey: "targetLanguage")
            SubtitleModel.defaultsStoreForTesting.set("zh", forKey: "sourceLanguage")

            let model = SubtitleModel()
            #expect(model.myLanguage == "ja")
            #expect(model.theirLanguage == "zh")

            model.resetLanguagesToDefault()
            #expect(model.myLanguage == "zh")
            #expect(model.theirLanguage == "en")
        }
    }

    /// A fresh install, with nothing stored, must come up as Chinese/English
    /// rather than following the system or whatever the picker lists first.
    @Test func aFreshInstallDefaultsToChineseAndEnglish() {
        withRestoredDefaults {
            SubtitleModel.defaultsStoreForTesting.removeObject(forKey: "targetLanguage")
            SubtitleModel.defaultsStoreForTesting.removeObject(forKey: "sourceLanguage")

            let model = SubtitleModel()
            #expect(model.myLanguage == "zh")
            #expect(model.theirLanguage == "en")
            #expect(model.usesDefaultLanguagePair)
        }
    }

    /// Defaults written by an older build could hold "" for auto-detect, or the
    /// same language on both sides. Either way the pair has to come up usable.
    @Test func anUnusableStoredPairIsRepairedOnLoad() {
        withRestoredDefaults {
            SubtitleModel.defaultsStoreForTesting.set("zh", forKey: "targetLanguage")
            SubtitleModel.defaultsStoreForTesting.set("", forKey: "sourceLanguage")

            let model = SubtitleModel()
            #expect(model.hasUsableLanguagePair)
            #expect(model.myLanguage == "zh")
            #expect(model.theirLanguage == "en")
        }
    }

    @Test func aCollidingStoredPairIsRepairedOnLoad() {
        withRestoredDefaults {
            SubtitleModel.defaultsStoreForTesting.set("ja", forKey: "targetLanguage")
            SubtitleModel.defaultsStoreForTesting.set("ja", forKey: "sourceLanguage")

            let model = SubtitleModel()
            #expect(model.hasUsableLanguagePair)
            #expect(model.myLanguage == "ja")
        }
    }
}

/// The other stored options. Each is a separate defaults key, and each was
/// worth checking rather than assumed — the language pair persisted too, and
/// still came back wrong.
// Serialized: these swap the shared defaults store, so running two of
// them at once would leave each reading the other's suite.
@MainActor
@Suite(.serialized)
struct OtherPreferencePersistenceTests {

    private func withRestoredDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    @Test func theAudioSourceDefaultsToContinuityAndPersistsAReplacement() {
        withRestoredDefaults {
            let first = SubtitleModel()
            #expect(first.sourceBundleID == callAudioBundleID)

            first.sourceBundleID = "com.example.conference"
            #expect(SubtitleModel().sourceBundleID == "com.example.conference")
        }
    }

    @Test func routeDevicesAndVolumesSurviveANewModel() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.remoteOutputDeviceUID = "SpeakerUID"
            first.remoteOriginalVolume = 0.35
            first.remoteTranslationVolume = 1.25
            first.localOriginalVolume = 0.7
            first.localTranslationVolume = 1.5

            let second = SubtitleModel()
            #expect(second.remoteOutputDeviceUID == "SpeakerUID")
            #expect(second.remoteOriginalVolume == 0.35)
            #expect(second.remoteTranslationVolume == 1.25)
            #expect(second.localOriginalVolume == 0.7)
            #expect(second.localTranslationVolume == 1.5)
        }
    }

    /// Volumes are live controls, so each change has to reach the engine and
    /// the store on its own rather than being read once at Start. The engine
    /// half needs a real device; what is checkable here is that every write
    /// still lands clamped, including the ones made while a session runs.
    @Test func volumeChangesAreClampedOnEveryWrite() {
        withRestoredDefaults {
            let model = SubtitleModel()
            model.remoteOriginalVolume = 5
            model.remoteTranslationVolume = -1
            model.localOriginalVolume = 2.5
            model.localTranslationVolume = -0.5

            #expect(SubtitleModel().remoteOriginalVolume == 2)
            #expect(SubtitleModel().remoteTranslationVolume == 0)
            #expect(SubtitleModel().localOriginalVolume == 2)
            #expect(SubtitleModel().localTranslationVolume == 0)
        }
    }

    @Test func zeroTranslationGainDisablesModelAudioPerDirection() {
        withRestoredDefaults {
            let model = SubtitleModel()
            model.outputDeviceUID = "LoopbackUID"
            model.remoteTranslationVolume = 0
            model.localTranslationVolume = 0

            #expect(!model.speaksRemoteTranslation)
            #expect(!model.speaksTranslation)
        }
    }

    @Test func theOutputDeviceSurvivesANewModel() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.outputDeviceUID = "SomeLoopbackUID"

            let second = SubtitleModel()
            #expect(second.outputDeviceUID == "SomeLoopbackUID")
            #expect(second.speaksTranslation)
        }
    }

    @Test func turningSpeechOffSurvivesANewModel() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.outputDeviceUID = ""

            let second = SubtitleModel()
            #expect(second.outputDeviceUID.isEmpty)
            #expect(!second.speaksTranslation)
        }
    }

    @Test func theVoiceCloneToggleSurvivesANewModel() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.clonesVoice = true
            #expect(SubtitleModel().clonesVoice)

            first.clonesVoice = false
            #expect(!SubtitleModel().clonesVoice)
        }
    }

    @Test func theRegionSurvivesANewModel() {
        withRestoredDefaults {
            let first = SubtitleModel()
            first.region = .singapore
            #expect(SubtitleModel().region == .singapore)

            first.region = .beijing
            #expect(SubtitleModel().region == .beijing)
        }
    }

    /// Nothing stored means Beijing, which is the region the credentials in the
    /// README are issued for.
    @Test func theRegionDefaultsToBeijing() {
        withRestoredDefaults {
            SubtitleModel.defaultsStoreForTesting.removeObject(forKey: "translationRegion")
            #expect(SubtitleModel().region == .beijing)
        }
    }
}

/// The interface language is stored separately from the translation options,
/// through its own singleton, so it gets its own round trip.
// Serialized: these swap the shared defaults store, so running two of
// them at once would leave each reading the other's suite.
@MainActor
@Suite(.serialized)
struct InterfaceLanguagePersistenceTests {

    @Test func theChosenInterfaceLanguageIsWrittenToDefaults() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "appLanguage")
        defer { defaults.set(saved, forKey: "appLanguage") }

        let store = LocalizationStore.shared
        let original = store.language
        defer { store.language = original }

        // didSet skips unchanged values, and the starting language follows the
        // system locale; start from Chinese so the next assignment is a change.
        store.language = .chinese
        store.language = .english
        #expect(defaults.string(forKey: "appLanguage") == "en")

        store.language = .chinese
        #expect(defaults.string(forKey: "appLanguage") == "zh-Hans")
    }
}

/// The reading preferences: text size, timestamps and whether the source line
/// is kept under a translation.
///
/// Worth pinning because two of the three default to *on*, which
/// `bool(forKey:)` cannot express — it answers false for a key nobody has
/// written, and reading it directly would turn them both off on every fresh
/// install. The first implementation here stored them inverted to dodge that
/// and produced a worse bug: a stored `true` then meant "off", so a key written
/// by anything else read backwards. These tests cover both halves.
// Serialized: these swap the shared defaults store, so running two of
// them at once would leave each reading the other's suite.
@MainActor
@Suite(.serialized)
struct DisplayPreferenceTests {

    private func withIsolatedDefaults(_ body: () -> Void) {
        SubtitleModel.withTemporaryDefaults(body)
    }

    @Test func aFreshInstallShowsTimestampsAndSourceText() {
        withIsolatedDefaults {
            let model = SubtitleModel()

            #expect(model.showsTimestamps)
            #expect(model.showsSourceText)
        }
    }

    /// Medium is the size the board was designed at.
    @Test func aFreshInstallReadsAtTheMediumSize() {
        withIsolatedDefaults {
            #expect(SubtitleModel().transcriptSize == .medium)
        }
    }

    @Test func eachPreferenceSurvivesANewModel() {
        withIsolatedDefaults {
            let first = SubtitleModel()
            first.transcriptSize = .extraLarge
            first.showsTimestamps = false
            first.showsSourceText = false

            let second = SubtitleModel()
            #expect(second.transcriptSize == .extraLarge)
            #expect(!second.showsTimestamps)
            #expect(!second.showsSourceText)
        }
    }

    /// Switching a toggle off and back on has to land on the default again,
    /// which is the round trip the inverted storage could break in one
    /// direction only.
    @Test func togglingBackOnIsStoredAsOn() {
        withIsolatedDefaults {
            let first = SubtitleModel()
            first.showsTimestamps = false
            first.showsTimestamps = true

            #expect(SubtitleModel().showsTimestamps)
        }
    }

    /// A stored value has to mean what its key says, so that a `true` written
    /// by an older build, a test, or `defaults write` reads as *on*. This is
    /// the regression the inverted storage caused: it showed up as timestamps
    /// silently disabled on a board whose preference read as enabled.
    @Test func aStoredTrueMeansOn() {
        withIsolatedDefaults {
            let store = SubtitleModel.defaultsStoreForTesting
            store.set(true, forKey: "showsTimestamps")
            store.set(true, forKey: "showsSourceText")

            let model = SubtitleModel()
            #expect(model.showsTimestamps)
            #expect(model.showsSourceText)
        }
    }

    @Test func aStoredFalseMeansOff() {
        withIsolatedDefaults {
            let store = SubtitleModel.defaultsStoreForTesting
            store.set(false, forKey: "showsTimestamps")
            store.set(false, forKey: "showsSourceText")

            let model = SubtitleModel()
            #expect(!model.showsTimestamps)
            #expect(!model.showsSourceText)
        }
    }

    /// The sizes have to be strictly increasing, or the picker offers two
    /// options that draw the same board.
    @Test func theSizesIncrease() {
        let sizes = SubtitleModel.TranscriptSize.allCases
        for (smaller, larger) in zip(sizes, sizes.dropFirst()) {
            #expect(smaller.primary < larger.primary)
            #expect(smaller.secondary < larger.secondary)
            // The source line never outgrows the line it sits under.
            #expect(smaller.secondary < smaller.primary)
        }
    }
}

/// The board carries the time each utterance began, and the copy button puts
/// it on the clipboard whether or not the board is currently showing it.
@MainActor
struct TranscriptTimestampTests {

    @Test func everyEntryCarriesAStartTime() {
        let model = SubtitleModel()
        let before = Date.now
        model.ingestForTesting(.transcriptDelta("你好"))

        let started = model.entries[0].startedAt
        #expect(started >= before)
        #expect(started <= .now)
    }

    /// The time is pinned when the utterance opens, not when it closes, so a
    /// long sentence is filed under when the speaker started it.
    @Test func theTimeDoesNotMoveWhileTheUtteranceStreams() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptDelta("Hello"))
        let opened = model.entries[0].startedAt

        model.ingestForTesting(.transcriptDelta(", please go ahead"))
        model.ingestForTesting(.translationComplete("你好，请讲"))

        #expect(model.entries[0].startedAt == opened)
    }

    /// Pasted into notes, a transcript has lost the running session that made
    /// "when" obvious — so the copied text carries the time even though the
    /// board treats showing it as a density choice.
    @Test func copiedTextCarriesTheTimeAndTheSpeaker() {
        let model = SubtitleModel()
        model.showsTimestamps = false
        model.ingestForTesting(.transcriptComplete("Hello"), from: .remote)
        model.ingestForTesting(.translationComplete("你好"), from: .remote)

        let text = model.transcriptText
        #expect(text.contains(model.entries[0].timeLabel))
        #expect(text.contains(SubtitleModel.Direction.remote.label))
        #expect(text.contains("Hello"))
        #expect(text.contains("你好"))
    }
}

// MARK: - run grouping

/// The board drops a card's header when the card above it came from the same
/// side, and gives air to one that opens a new speaker's run. Both facts used
/// to be re-derived in the view from a neighbouring index on every redraw;
/// they are now carried on the entry and written where the board grows.
///
/// That move is only safe if the flags stay true through the two things that
/// change what sits above a card: a new utterance arriving, and an empty one
/// being dropped when it seals. These cover both — with the flags wrong the
/// app still runs and still says the right words, it just groups a
/// conversation that never happened.
@MainActor
struct RunGroupingTests {

    /// The first card starts no *new* run, so it takes neither the header
    /// suppression nor the leading gap.
    @Test func theFirstCardOpensNothing() {
        let model = SubtitleModel()
        model.ingestForTesting(.transcriptDelta("Hello"), from: .remote)

        #expect(!model.entries[0].continuesRun)
        #expect(!model.entries[0].startsNewSpeaker)
    }

    /// Two turns from one side: the second continues the run and drops its
    /// header.
    @Test func aSecondTurnFromTheSameSideContinuesTheRun() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("One"), from: .remote)
        model.ingestForTesting(.translationDelta("Two"), from: .remote)

        #expect(model.entries.count == 2)
        #expect(model.entries[1].continuesRun)
        #expect(!model.entries[1].startsNewSpeaker)
    }

    /// A turn from the other side breaks the run and takes the gap.
    @Test func theOtherSideStartsANewRun() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("One"), from: .remote)
        model.ingestForTesting(.translationDelta("一"), from: .local)

        #expect(model.entries.count == 2)
        #expect(!model.entries[1].continuesRun)
        #expect(model.entries[1].startsNewSpeaker)
    }

    /// The case the stored flags could get wrong and the derived ones could
    /// not: an utterance that closes with nothing in it is dropped from the
    /// board, which hands the card below it a different neighbour.
    ///
    /// Here a remote card is followed by an empty local one and then another
    /// remote. Once the empty card goes, the last card follows a card from
    /// its own side — so it continues that run rather than opening one.
    @Test func droppingAnEmptyUtteranceRepairsTheCardBelowIt() {
        let model = SubtitleModel()
        model.ingestForTesting(.translationComplete("One"), from: .remote)
        // Opens a local entry and seals it while still empty, so it is
        // removed rather than kept.
        model.ingestForTesting(.speechStarted, from: .local)
        model.ingestForTesting(.translationDelta(""), from: .local)
        model.ingestForTesting(.finished, from: .local)
        model.ingestForTesting(.translationDelta("Two"), from: .remote)

        // The empty local card left no trace.
        #expect(model.entries.count == 2)
        #expect(model.entries.allSatisfy { $0.direction == .remote })
        // And the survivor below it groups against what actually precedes it.
        #expect(model.entries[1].continuesRun)
        #expect(!model.entries[1].startsNewSpeaker)
    }

    /// The flags a long alternating board ends up with must match what a
    /// straight read of the finished board says they should be — the property
    /// the view used to compute for itself.
    @Test func flagsAgreeWithTheFinishedBoard() {
        let model = SubtitleModel()
        let script: [(SubtitleModel.Direction, String)] = [
            (.remote, "a"), (.remote, "b"), (.local, "c"),
            (.local, "d"), (.remote, "e"), (.local, "f"),
        ]
        for (direction, text) in script {
            model.ingestForTesting(.translationComplete(text), from: direction)
        }

        #expect(model.entries.count == script.count)
        for index in model.entries.indices {
            let expected = index > 0
                && model.entries[index - 1].direction == model.entries[index].direction
            #expect(model.entries[index].continuesRun == expected)
            #expect(model.entries[index].startsNewSpeaker == (index > 0 && !expected))
        }
    }
}

// MARK: - surviving a dropped socket

/// A call has quiet stretches, and the service closes a session that has gone
/// quiet. Before reconnecting, that ended the subtitles for the rest of the
/// call while the app went on claiming to run: capture still worked, buffers
/// still converted, and every one of them was dropped into a dead socket.
///
/// The reopen itself needs a live service to exercise. What these pin is the
/// part that decides whether the sentence spoken *across* the gap survives —
/// which is the difference between a reconnect the user never notices and one
/// that costs them the words that prompted it.
struct ReconnectBufferTests {

    private func makeClient() -> QwenTranslationClient {
        QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "test", targetLanguage: "en",
            sourceLanguage: "zh"
        ))
    }

    /// Sixteen-bit samples, so the byte budget means what the comment says.
    private func audio(bytes: Int) -> Data {
        Data(repeating: 0x01, count: bytes)
    }

    /// The fix in one test: audio handed over while the socket is down is
    /// kept, not discarded.
    @Test func audioSpokenDuringTheGapIsKept() {
        let client = makeClient()
        client.simulateDropForTesting()

        client.sendAudio(audio(bytes: 3_200))

        #expect(client.bufferedBytesForTesting == 3_200)
    }

    /// And replayed in order once the reopened session is configured.
    @Test func heldAudioIsReplayedInOrder() {
        let client = makeClient()
        client.simulateDropForTesting()

        let first = Data(repeating: 0x01, count: 320)
        let second = Data(repeating: 0x02, count: 320)
        client.sendAudio(first)
        client.sendAudio(second)

        #expect(client.drainBufferForTesting() == [first, second])
        // Draining hands the audio on rather than keeping a second copy.
        #expect(client.bufferedBytesForTesting == 0)
    }

    /// An outage longer than the buffer's budget must not grow without end —
    /// the audio is arriving from a live capture that never pauses.
    @Test func aLongOutageIsBoundedToTheMostRecentAudio() {
        let client = makeClient()
        client.simulateDropForTesting()

        let budget = QwenTranslationClient.reconnectBufferBytesForTesting
        let chunk = 3_200
        // Twice the budget's worth, in order.
        for _ in 0..<((budget / chunk) * 2) {
            client.sendAudio(audio(bytes: chunk))
        }

        #expect(client.bufferedBytesForTesting <= budget)
        #expect(client.bufferedBytesForTesting > 0)
    }

    /// Trimming drops the oldest audio, not the newest: what is worth keeping
    /// across a gap is the words just spoken, and stale speech arrives too
    /// late to be worth translating anyway.
    @Test func trimmingDropsTheOldestAudioFirst() {
        let client = makeClient()
        client.simulateDropForTesting()

        let budget = QwenTranslationClient.reconnectBufferBytesForTesting
        let chunk = 3_200
        let newest = Data(repeating: 0xFF, count: chunk)
        for _ in 0..<((budget / chunk) + 4) {
            client.sendAudio(audio(bytes: chunk))
        }
        client.sendAudio(newest)

        #expect(client.bufferedChunksForTesting.last == newest)
    }

    /// A retired client is one the caller finished with. Capture can outlive
    /// the session by a buffer or two, and holding that audio would mean a
    /// stopped session quietly retaining the last second of a call.
    @Test func aRetiredClientHoldsNothing() {
        let client = makeClient()
        client.simulateDropForTesting()
        client.retireForTesting()

        client.sendAudio(audio(bytes: 3_200))

        #expect(client.bufferedBytesForTesting == 0)
    }

    /// `close()` is the caller saying they are done, so it must leave nothing
    /// behind and nothing pending a reopen.
    @Test func closingClearsWhatWasHeld() {
        let client = makeClient()
        client.simulateDropForTesting()
        client.sendAudio(audio(bytes: 3_200))
        #expect(client.bufferedBytesForTesting == 3_200)

        client.close()

        #expect(client.bufferedBytesForTesting == 0)
        // And a late buffer from a capture still winding down is ignored.
        client.sendAudio(audio(bytes: 3_200))
        #expect(client.bufferedBytesForTesting == 0)
    }

    /// Covers sequential head advancement under backlog (A → B) and the exact
    /// close/enqueue race (C capturing the live task right before `close()`
    /// clears the queue while B is still in flight).
    @Test func closingWhileAudioStreamsDoesNotCrashOutboundQueue() {
        let client = makeClient()
        let sent = LockedBox<(payloads: [String], completions: [@Sendable (Error?) -> Void])>(([], []))
        client.outboundSendForTesting = { text, completion in
            sent.withLock {
                $0.payloads.append(text)
                $0.completions.append(completion)
            }
        }
        client.installOpenSessionForTesting()

        let chunkA = Data(repeating: 0x01, count: 64)
        let chunkB = Data(repeating: 0x02, count: 64)
        let chunkC = Data(repeating: 0x03, count: 64)

        client.sendAudio(chunkA)
        client.sendAudio(chunkB)
        let whileAInFlight = client.outboundStateForTesting()
        #expect(whileAInFlight.pending == 1)
        #expect(whileAInFlight.inFlight)
        #expect(sent.current.payloads.count == 1)
        #expect(sent.current.payloads[0].contains(chunkA.base64EncodedString()))

        // Completing A must advance to B without skipping a frame.
        sent.current.completions[0](nil)
        let whileBInFlight = client.outboundStateForTesting()
        #expect(whileBInFlight.pending == 0)
        #expect(whileBInFlight.inFlight)
        #expect(sent.current.payloads.count == 2)
        #expect(sent.current.payloads[1].contains(chunkB.base64EncodedString()))

        // While B is in flight, close() clears the queue after C already read
        // the live task and generation, before C submits to outboundQueue.
        client.beforeOutboundEnqueueForTesting = { [weak client] in
            client?.close()
            _ = client?.outboundStateForTesting()
        }
        client.sendAudio(chunkC)
        client.beforeOutboundEnqueueForTesting = nil

        let afterLateEnqueue = client.outboundStateForTesting()
        #expect(afterLateEnqueue.pending == 0)
        #expect(afterLateEnqueue.inFlight)
        #expect(sent.current.payloads.count == 2)

        sent.current.completions[1](URLError(.cancelled))
        let afterCompletion = client.outboundStateForTesting()
        #expect(afterCompletion.pending == 0)
        #expect(!afterCompletion.inFlight)
        #expect(sent.current.payloads.count == 2)
        #expect(client.isFailed)
    }
}

/// qwen3.8 owns segmentation, and the session schema is the one thing a
/// refused `session.update` turns into a dead socket. What is worth pinning is
/// that every voice mode sends the nested speaker-detection block and none of
/// the qwen3.5 fields.
struct SessionConfigTests {
    private func config(
        voice: TranslationVoice = .preset,
        phrases: [String: String] = [:]
    ) -> QwenTranslationClient.Config {
        .init(apiKey: "test", workspaceID: "test", targetLanguage: "zh",
              sourceLanguage: "en", wantsAudio: voice != .preset,
              phrases: phrases, voice: voice)
    }

    private func turnDetection(
        _ config: QwenTranslationClient.Config
    ) -> [String: Any]? {
        let audio = config.sessionUpdate["audio"] as? [String: Any]
        return (audio?["input"] as? [String: Any])?["turn_detection"] as? [String: Any]
    }

    @Test func allVoiceModesUseQwen38SpeakerDetection() {
        for voice in [TranslationVoice.preset, .cloneOnce, .cloneEachReply] {
            let current = config(voice: voice)
            #expect(current.modelID == QwenTranslationClient.model)
            #expect(turnDetection(current)?["type"] as? String == "speaker_detection")
            #expect(turnDetection(current)?["threshold"] as? Double == 0.5)
            #expect(current.sessionUpdate["turn_detection"] == nil)
            #expect(current.sessionUpdate["input_audio_transcription"] == nil)
            #expect(turnDetection(current)?["silence_duration_ms"] == nil)
        }
    }

    /// The glossary reaches the wire as `translation.corpus.phrases`, and an
    /// empty one sends no corpus at all.
    @Test func glossaryIsSentAsCorpusPhrases() {
        let translation = config(phrases: ["人工智能": "AI"])
            .sessionUpdate["translation"] as? [String: Any]
        let corpus = translation?["corpus"] as? [String: Any]
        #expect(corpus?["phrases"] as? [String: String] == ["人工智能": "AI"])

        let plain = config().sessionUpdate["translation"] as? [String: Any]
        #expect(plain?["corpus"] == nil)
    }

    @Test func addressValidatesWorkspaceID() async {
        let valid = QwenTranslationClient.Config(
            apiKey: "test", workspaceID: " llm-abc123 ", region: .singapore, targetLanguage: "zh"
        )
        #expect(valid.url?.absoluteString
                == "wss://llm-abc123.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/realtime?model=\(QwenTranslationClient.model)")
        for invalid in ["", "   ", "-llm", "llm-", String(repeating: "a", count: 64)] {
            let candidate = QwenTranslationClient.Config(
                apiKey: "test", workspaceID: invalid, targetLanguage: "zh"
            )
            #expect(candidate.url == nil)
        }

        let failures = LockedBox<[String]>([])
        let client = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "https://llm-123.cn-beijing.maas.aliyuncs.com",
            targetLanguage: "zh"
        ))
        client.onEvent = { event in
            if case .failed(let message) = event.payload { failures.withLock { $0.append(message) } }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 1) == false)
        #expect(client.isFailed)
        #expect(failures.current.count == 1)
    }

    @Test @MainActor func startingWithMalformedQwenWorkspaceIDFailsWithoutStartingCapture() async throws {
        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .qwen
            model.scope = .localOnly
            created = model
        }
        let model = try #require(created)
        let captureStarts = LockedBox(0)
        model.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "https://llm-123.cn-beijing.maas.aliyuncs.com"))
        }
        model.onAudioSessionStartForTesting = {
            captureStarts.withLock { $0 += 1 }
        }

        model.start()
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.status == .failed(t("error.invalidWorkspaceID")))
        #expect(!model.isRunning)
        #expect(captureStarts.current == 0)
    }

    @Test @MainActor func internalRestartWithMalformedQwenWorkspaceIDFinalizesRecording() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "verelay-restart-recording-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SessionHistory(directory: directory)

        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel(history: history)
            model.provider = .qwen
            model.scope = .localOnly
            model.inputDeviceUID = ""
            model.outputDeviceUID = ""
            model.savesHistory = true
            model.savesRecording = true
            created = model
        }
        let model = try #require(created)
        let workspace = LockedBox("llm-valid")
        let captureStarts = LockedBox(0)
        model.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: workspace.current))
        }
        model.onAudioSessionStartForTesting = {
            captureStarts.withLock { $0 += 1 }
        }

        model.start()
        for _ in 0..<200 where captureStarts.current == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(captureStarts.current == 1)

        model.ingestForTesting(.transcriptComplete("hello"), from: .remote)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        for frame in 0..<48_000 {
            buffer.floatChannelData![0][frame] = 0.25 * sin(Float(frame) * 2 * .pi * 440 / 48_000)
        }
        model.feedAgentAudioForTesting(buffer)

        // Internal route rebuild keeps the open recorder across stop/start.
        model.stop(preserveRouteWatcher: true)
        workspace.withLock { $0 = "https://llm-123.cn-beijing.maas.aliyuncs.com" }
        model.start(preserveTranscript: true)
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.status == .failed(t("error.invalidWorkspaceID")))
        #expect(!model.isRunning)
        #expect(captureStarts.current == 1)
        let files = history.recordings(for: model.liveSessionID)
        #expect(files.count == 1)
        let recorded = try AVAudioFile(forReading: try #require(files.first))
        #expect(recorded.length > 0)
    }

    /// Cold-start route validation failures (missing explicit input, feedback
    /// loopback, missing remote output) must reset `isRunning` so the routing
    /// controls unlock, stop the route watcher, leave existing board entries,
    /// `liveSessionID`, `runningMode`, and `runningScope` intact, and allow an
    /// immediate retry once fixed.
    @Test @MainActor func routeValidationFailureUnlocksControlsAndPreservesExistingBoard() async throws {
        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .openai
            model.mode = .translate
            model.scope = .localOnly
            model.outputDeviceUID = ""
            created = model
        }
        let model = try #require(created)
        let captureStarts = LockedBox(0)
        model.loadCredentialsForTesting = { _ in
            .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
        }
        model.onAudioSessionStartForTesting = {
            captureStarts.withLock { $0 += 1 }
        }
        SubtitleModel.withTemporaryDefaults {
            model.ingestForTesting(.translationComplete("previous call"), from: .remote)
            model.beginForTesting(mode: .translate, scope: .localOnly)
            model.stop()
        }
        let preservedSessionID = model.liveSessionID
        #expect(model.entries.count == 1)
        #expect(model.runningMode == .translate)
        #expect(model.runningScope == .localOnly)

        // Case 1: missing explicit input device, while switching mode picker.
        let emptyRoute = AudioRouteSnapshot.Resolution(
            input: nil, remote: nil, local: nil,
            snapshot: .init(input: nil, remote: nil, local: nil)
        )
        SubtitleModel.withTemporaryDefaults {
            model.mode = .transcribe
            model.inputDeviceUID = "disconnected-usb-mic-\(UUID().uuidString)"
        }
        model.resolveRouteForTesting = { _, _, _ in emptyRoute }
        model.start()
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.status == .failed(t("audio.inputMissing")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.entries.count == 1)
        #expect(model.entries.first?.translation == "previous call")
        #expect(model.liveSessionID == preservedSessionID)
        #expect(model.runningMode == .translate)
        #expect(model.runningScope == .localOnly)
        #expect(captureStarts.current == 0)

        // Case 2: feedback loopback route (input reads back chosen loopback output).
        let loopbackUID = "BlackHole2ch_UID"
        let loopbackInput = AudioInputDevice(
            id: 101, name: "BlackHole 2ch", uid: loopbackUID, hasOutputStreams: true
        )
        let loopbackOutput = AudioOutputDevice(
            id: 101, name: "BlackHole 2ch", uid: loopbackUID, hasInputStreams: true
        )
        let loopbackEndpoint = AudioRouteSnapshot.Endpoint(
            id: 101, sampleRate: 48_000, alive: 1, channels: 2
        )
        SubtitleModel.withTemporaryDefaults {
            model.inputDeviceUID = loopbackUID
            model.outputDeviceUID = loopbackUID
        }
        model.resolveRouteForTesting = { _, _, _ in
            .init(
                input: loopbackInput, remote: nil, local: loopbackOutput,
                snapshot: .init(input: loopbackEndpoint, remote: nil, local: loopbackEndpoint)
            )
        }
        model.start()
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.status == .failed(t("audio.feedbackRoute")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.entries.count == 1)
        #expect(model.liveSessionID == preservedSessionID)
        #expect(model.runningScope == .localOnly)
        #expect(captureStarts.current == 0)

        // Case 3: missing explicit remote output device after switching from
        // `.localOnly` to `.remoteOnly`. During `.connecting`, `runningScope`
        // reflects `.remoteOnly` so Diagnostics does not falsely yield the mic;
        // once validation fails, `runningScope` restores to `.localOnly`.
        SubtitleModel.withTemporaryDefaults {
            model.scope = .remoteOnly
            model.remoteOutputDeviceUID = "disconnected-headphones-\(UUID().uuidString)"
        }
        model.resolveRouteForTesting = { _, _, _ in emptyRoute }
        model.start()
        #expect(model.isRunning)
        #expect(model.runningScope == .remoteOnly)
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.status == .failed(t("audio.remoteOutputMissing")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.entries.count == 1)
        #expect(model.liveSessionID == preservedSessionID)
        #expect(model.runningScope == .localOnly)
        #expect(captureStarts.current == 0)

        // Once the user fixes the route, Start works immediately without a manual Stop.
        SubtitleModel.withTemporaryDefaults {
            model.scope = .localOnly
            model.inputDeviceUID = ""
            model.outputDeviceUID = ""
            model.remoteOutputDeviceUID = ""
        }
        model.resolveRouteForTesting = { _, _, _ in emptyRoute }
        model.start()
        for _ in 0..<200 where captureStarts.current == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isRunning)
        #expect(model.isWatchingRoutesForTesting)
        #expect(captureStarts.current == 1)
        model.stop()
    }

    /// Hot-unplugging the selected mic during a recorded call triggers an
    /// internal rebuild (`stop(preserveRouteWatcher: true)` then
    /// `start(preserveTranscript: true)`). When validation rejects the missing
    /// device, the open recording must still be finalized cleanly and controls
    /// unlocked.
    @Test @MainActor func hotUnplugRouteFailureFinalizesOpenRecordingAndUnlocksControls() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "verelay-unplug-recording-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SessionHistory(directory: directory)
        let micUID = "usb-mic-hot-unplug-\(UUID().uuidString)"
        let usbMic = AudioInputDevice(id: 201, name: "USB Mic", uid: micUID, hasOutputStreams: false)
        let micPresent = LockedBox(true)

        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel(history: history)
            model.provider = .openai
            model.scope = .both
            model.inputDeviceUID = micUID
            model.outputDeviceUID = ""
            model.remoteOutputDeviceUID = ""
            model.savesHistory = true
            model.savesRecording = true
            created = model
        }
        let model = try #require(created)
        let captureStarts = LockedBox(0)
        model.loadCredentialsForTesting = { _ in
            .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
        }
        model.onAudioSessionStartForTesting = {
            captureStarts.withLock { $0 += 1 }
        }
        let usbMicEndpoint = AudioRouteSnapshot.Endpoint(
            id: 201, sampleRate: 48_000, alive: 1, channels: 1
        )
        model.resolveRouteForTesting = { _, _, _ in
            if micPresent.current {
                return .init(
                    input: usbMic, remote: nil, local: nil,
                    snapshot: .init(input: usbMicEndpoint, remote: nil, local: nil)
                )
            }
            return .init(
                input: nil, remote: nil, local: nil,
                snapshot: .init(input: nil, remote: nil, local: nil)
            )
        }

        model.start()
        for _ in 0..<200 where captureStarts.current == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(captureStarts.current == 1)
        #expect(model.isWatchingRoutesForTesting)

        model.ingestForTesting(.transcriptComplete("before unplug"), from: .remote)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        for frame in 0..<48_000 {
            buffer.floatChannelData![0][frame] = 0.25 * sin(Float(frame) * 2 * .pi * 440 / 48_000)
        }
        model.feedAgentAudioForTesting(buffer)

        // Same explicit mic disappears right before the internal route rebuild.
        micPresent.withLock { $0 = false }
        model.stop(preserveRouteWatcher: true)
        model.start(preserveTranscript: true)
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.status == .failed(t("audio.inputMissing")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.entries.count == 1)
        #expect(captureStarts.current == 1)
        let files = history.recordings(for: model.liveSessionID)
        #expect(files.count == 1)
        let recorded = try AVAudioFile(forReading: try #require(files.first))
        #expect(recorded.length > 0)
    }

    /// If a flaky microphone goes offline between device lookup and snapshot
    /// capture (alive=0, channels=0), validation must treat it as missing BEFORE
    /// clearing previous board entries, changing `liveSessionID`, or starting
    /// capture; an offline explicit local output degrades cleanly and rebuilds
    /// when it returns. And when a running session rebuilds after a transient
    /// disconnect, the watcher baseline must re-sync so a second disconnect is
    /// still caught regardless of unrelated HAL/timer evaluations.
    @Test @MainActor func routeWatcherSyncCatchesStartupAndPostRebuildDisconnects() async throws {
        enum MicState: Sendable { case offlineSnapshot, online, transientDrop, missing }
        let micUID = "usb-mic-flaky-\(UUID().uuidString)"
        let localOutUID = "usb-out-flaky-\(UUID().uuidString)"
        let usbMic = AudioInputDevice(id: 202, name: "USB Mic", uid: micUID, hasOutputStreams: false)
        let localOut = AudioOutputDevice(id: 204, name: "USB DAC", uid: localOutUID, hasInputStreams: false)
        let liveMicEndpoint = AudioRouteSnapshot.Endpoint(id: 202, sampleRate: 48_000, alive: 1, channels: 1)
        let deadMicEndpoint = AudioRouteSnapshot.Endpoint(id: 202, sampleRate: 0, alive: 0, channels: 0)
        let liveOutEndpoint = AudioRouteSnapshot.Endpoint(id: 204, sampleRate: 48_000, alive: 1, channels: 2)
        let deadOutEndpoint = AudioRouteSnapshot.Endpoint(id: 204, sampleRate: 0, alive: 0, channels: 0)
        let micState = LockedBox(MicState.offlineSnapshot)
        let localOutLive = LockedBox(false)
        let captureStarts = LockedBox(0)

        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .openai
            model.mode = .translate
            model.scope = .remoteOnly
            model.inputDeviceUID = micUID
            model.outputDeviceUID = ""
            created = model
        }
        let model = try #require(created)
        model.loadCredentialsForTesting = { _ in
            .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
        }
        model.onAudioSessionStartForTesting = { captureStarts.withLock { $0 += 1 } }
        model.resolveRouteForTesting = { _, outputUID, _ in
            let state = micState.withLock { current -> MicState in
                if current == .transientDrop {
                    current = .online
                    return .missing
                }
                return current
            }
            let input: AudioInputDevice?
            let inputEndpoint: AudioRouteSnapshot.Endpoint?
            switch state {
            case .offlineSnapshot:
                input = usbMic
                inputEndpoint = deadMicEndpoint
            case .online:
                input = usbMic
                inputEndpoint = liveMicEndpoint
            case .missing, .transientDrop:
                input = nil
                inputEndpoint = nil
            }
            let wantsLocalOut = !outputUID.isEmpty
            let local: AudioOutputDevice? = wantsLocalOut ? localOut : nil
            let localEndpoint: AudioRouteSnapshot.Endpoint? = wantsLocalOut
                ? (localOutLive.current ? liveOutEndpoint : deadOutEndpoint)
                : nil
            return .init(
                input: input, remote: nil, local: local,
                snapshot: .init(input: inputEndpoint, remote: nil, local: localEndpoint)
            )
        }
        SubtitleModel.withTemporaryDefaults {
            model.ingestForTesting(.translationComplete("previous call"), from: .remote)
            model.beginForTesting(mode: .translate, scope: .remoteOnly)
            model.stop()
            model.mode = .transcribe
            model.scope = .localOnly
        }
        let previousSessionID = model.liveSessionID

        // Part 1: lookup returned `usbMic`, but the same snapshot already read
        // `alive = 0, channels = 0` — must abort BEFORE clearing the board.
        model.start()
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.status == .failed(t("audio.inputMissing")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.entries.first?.translation == "previous call")
        #expect(model.liveSessionID == previousSessionID)
        #expect(model.runningMode == .translate)
        #expect(model.runningScope == .remoteOnly)
        #expect(captureStarts.current == 0)

        // Part 1b: explicit remote output resolves to a device whose snapshot
        // already reports `alive = 0` — must also abort BEFORE clearing board.
        let remoteOutUID = "usb-remote-\(UUID().uuidString)"
        let remoteOut = AudioOutputDevice(id: 205, name: "USB Headphones", uid: remoteOutUID, hasInputStreams: false)
        let deadRemoteEndpoint = AudioRouteSnapshot.Endpoint(id: 205, sampleRate: 0, alive: 0, channels: 0)
        SubtitleModel.withTemporaryDefaults {
            model.scope = .remoteOnly
            model.remoteOutputDeviceUID = remoteOutUID
        }
        let originalResolver = model.resolveRouteForTesting
        model.resolveRouteForTesting = { _, _, _ in
            .init(
                input: nil, remote: remoteOut, local: nil,
                snapshot: .init(input: nil, remote: deadRemoteEndpoint, local: nil)
            )
        }
        model.start()
        for _ in 0..<200 where model.status == .connecting {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.status == .failed(t("audio.remoteOutputMissing")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.entries.first?.translation == "previous call")
        #expect(model.liveSessionID == previousSessionID)
        #expect(model.runningScope == .remoteOnly)
        #expect(captureStarts.current == 0)
        model.resolveRouteForTesting = originalResolver

        // Part 2: mic is online while explicit local output snapshot is dead
        // (`alive = 0`): startup succeeds with downgrade notice and rebuilds
        // once the local output comes online.
        micState.withLock { $0 = .online }
        localOutLive.withLock { $0 = false }
        SubtitleModel.withTemporaryDefaults {
            model.scope = .localOnly
            model.remoteOutputDeviceUID = ""
            model.outputDeviceUID = localOutUID
        }
        model.start()
        for _ in 0..<200 where captureStarts.current < 1 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isRunning)
        #expect(model.isWatchingRoutesForTesting)
        #expect(model.audioNotice == t("audio.outputMissing"))

        localOutLive.withLock { $0 = true }
        model.triggerRouteEvaluationForTesting()
        for _ in 0..<200 where captureStarts.current < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isRunning)
        #expect(captureStarts.current == 2)
        // Once live, `validated()` passes `localOut` through to `startPlayer`
        // rather than reporting it missing (the synthetic device ID cannot
        // open real Core Audio output, so `audioNotice` is never `outputMissing`).
        #expect(model.audioNotice != t("audio.outputMissing"))

        // Part 3: mic drops transiently (watcher catches nil, then mic is back
        // online when rebuild syncs), then drops permanently. Because rebuild
        // re-synced the watcher baseline to online, the second drop is caught
        // deterministically without relying on call-count assumptions.
        micState.withLock { $0 = .transientDrop }
        model.triggerRouteEvaluationForTesting()
        for _ in 0..<200 where captureStarts.current < 3 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isRunning)
        #expect(captureStarts.current == 3)

        micState.withLock { $0 = .missing }
        model.triggerRouteEvaluationForTesting()
        for _ in 0..<200 {
            if !model.isRunning, model.status == .failed(t("audio.inputMissing")) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.status == .failed(t("audio.inputMissing")))
        #expect(!model.isRunning)
        #expect(!model.isWatchingRoutesForTesting)
        #expect(captureStarts.current == 3)
    }

    @Test func rebuiltRouteWatcherUsesTheNewReaderAndCallback() async throws {
        let watcher = AudioRouteWatcher()
        defer { watcher.stop() }
        let reads = LockedBox(0)
        let freshChanges = LockedBox(0)
        let empty = AudioRouteSnapshot.Resolution(
            input: nil, remote: nil, local: nil,
            snapshot: .init(input: nil, remote: nil, local: nil)
        )
        _ = await watcher.sync { empty } onChange: { Issue.record("old session notified") }
        _ = await watcher.sync {
            reads.withLock { $0 += 1 }
            var current = empty
            if reads.current > 1 {
                current.snapshot = .init(input: .init(id: 203, sampleRate: 48_000, alive: 1, channels: 1),
                                         remote: nil, local: nil)
            }
            return current
        } onChange: { freshChanges.withLock { $0 += 1 } }
        watcher.evaluateForTesting()
        try #require(await waitUntil { freshChanges.current == 1 })
    }

    /// A queued route-change callback from an already-stopped watcher must be
    /// ignored if the user stopped and immediately started a fresh session.
    @Test @MainActor func staleWatcherCallbackAfterStopCannotInterruptNewSession() async throws {
        let micUID = "usb-mic-stale-watcher-\(UUID().uuidString)"
        let usbMic = AudioInputDevice(id: 203, name: "USB Mic", uid: micUID, hasOutputStreams: false)
        let liveMicEndpoint = AudioRouteSnapshot.Endpoint(id: 203, sampleRate: 48_000, alive: 1, channels: 1)
        let micPresent = LockedBox(true)
        let captureStarts = LockedBox(0)

        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .openai
            model.scope = .localOnly
            model.inputDeviceUID = micUID
            model.outputDeviceUID = ""
            created = model
        }
        let model = try #require(created)
        model.loadCredentialsForTesting = { _ in
            .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
        }
        model.onAudioSessionStartForTesting = { captureStarts.withLock { $0 += 1 } }
        model.resolveRouteForTesting = { _, _, _ in
            if micPresent.current {
                return .init(
                    input: usbMic, remote: nil, local: nil,
                    snapshot: .init(input: liveMicEndpoint, remote: nil, local: nil)
                )
            }
            return .init(
                input: nil, remote: nil, local: nil,
                snapshot: .init(input: nil, remote: nil, local: nil)
            )
        }

        model.start()
        for _ in 0..<200 where captureStarts.current < 1 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let firstSessionID = model.liveSessionID

        // Trigger the old watcher's callback onto MainActor, then immediately
        // stop and start a brand-new session before the queued Task executes.
        micPresent.withLock { $0 = false }
        model.triggerRouteEvaluationForTesting()
        model.stop()
        micPresent.withLock { $0 = true }
        model.start()
        for _ in 0..<200 where captureStarts.current < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))

        #expect(model.isRunning)
        #expect(model.liveSessionID != firstSessionID)
        #expect(captureStarts.current == 2)
        model.stop()
    }

    /// Stopping while an earlier startup preparation is in flight and
    /// immediately starting again must prevent the stale preparation from
    /// overwriting or aborting the newer session. Each `start()` snapshots its
    /// own credential loader, keeping ordering 100% deterministic.
    @Test @MainActor func staleStartupPreparationCannotOverwriteNewerSession() async throws {
        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .openai
            model.scope = .localOnly
            model.inputDeviceUID = ""
            model.outputDeviceUID = ""
            created = model
        }
        let model = try #require(created)
        let staleFinished = LockedBox(false)
        let captureStarts = LockedBox(0)
        model.resolveRouteForTesting = { _, _, _ in
            .init(
                input: nil, remote: nil, local: nil,
                snapshot: .init(input: nil, remote: nil, local: nil)
            )
        }
        model.onAudioSessionStartForTesting = { captureStarts.withLock { $0 += 1 } }

        // Start #1 captures an invalid credential loader.
        model.loadCredentialsForTesting = { _ in
            staleFinished.withLock { $0 = true }
            return .openai(.init(apiKey: ""))
        }
        model.start()
        model.stop()

        // Start #2 captures a valid credential loader independent of #1's scheduling.
        model.loadCredentialsForTesting = { _ in
            .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
        }
        model.start()
        for _ in 0..<200 where captureStarts.current == 0 || !staleFinished.current {
            try? await Task.sleep(for: .milliseconds(10))
        }
        await Task.yield()
        #expect(model.isRunning)
        #expect(model.isWatchingRoutesForTesting)
        #expect(captureStarts.current == 1)
        model.stop()
    }

    @Test func glossaryParsesOnePairPerLine() {
        let parsed = Glossary.parse("""
        人工智能 = Artificial Intelligence
        # a comment
        Kubernetes => K8s
        机器学习 → machine learning
        no separator here
        = missing source
        大模型\tLLM
        """)
        #expect(parsed == [
            "人工智能": "Artificial Intelligence",
            "Kubernetes": "K8s",
            "机器学习": "machine learning",
            "大模型": "LLM",
        ])
    }

    @Test func glossarySurvivesRelaunch() async {
        await MainActor.run {
            SubtitleModel.withTemporaryDefaults {
                let first = SubtitleModel()
                first.glossaryText = "报价 = quote"
                first.gatesMicrophoneSilence = true

                let second = SubtitleModel()
                #expect(second.glossary == ["报价": "quote"])
                #expect(second.gatesMicrophoneSilence)
            }
        }
    }
}

/// The gate stops paying for silence without costing a word: it must keep
/// sending through a normal pause, stop only after the hangover, and hand
/// back the pre-roll in order when sound resumes.
struct SilenceGateTests {
    /// 40 ms at 16 kHz mono Int16, every sample at `level`.
    private func chunk(_ level: Int16) -> Data {
        var samples = [Int16](repeating: level, count: 640)
        return Data(bytes: &samples, count: samples.count * 2)
    }

    @Test func pausesOnlyAfterTheHangover() {
        var gate = SilenceGate(threshold: 8, hangoverSeconds: 0.2, prerollSeconds: 0.08)
        #expect(gate.admit(chunk(1_000)).count == 1)
        // 0.2 s is five 40 ms chunks: all five still go out, then it shuts.
        for _ in 0..<5 { #expect(gate.admit(chunk(0)).count == 1) }
        #expect(!gate.isOpen)
        #expect(gate.admit(chunk(0)).isEmpty)
    }

    @Test func resumesWithThePrerollInOrder() {
        var gate = SilenceGate(threshold: 8, hangoverSeconds: 0.04, prerollSeconds: 0.08)
        _ = gate.admit(chunk(0))
        #expect(!gate.isOpen)
        let quiet = [chunk(1), chunk(2), chunk(3)]
        for part in quiet { #expect(gate.admit(part).isEmpty) }
        let onset = chunk(500)
        // Only the last 80 ms of silence is kept ahead of the onset.
        #expect(gate.admit(onset) == [chunk(2), chunk(3), onset])
        #expect(gate.isOpen)
    }

    @Test func soundDuringTheHangoverKeepsItOpen() {
        var gate = SilenceGate(threshold: 8, hangoverSeconds: 0.08, prerollSeconds: 0)
        _ = gate.admit(chunk(0))
        _ = gate.admit(chunk(900))
        _ = gate.admit(chunk(0))
        #expect(gate.isOpen)
    }

    @Test func peakHandlesTheMostNegativeSample() {
        #expect(SilenceGate.peak(of: chunk(.min)) == 32_768)
    }

    private func clickChunk(spike: Int16, floor: Int16 = 60) -> Data {
        var samples = [Int16](repeating: floor, count: 640)
        samples[10] = spike
        return Data(bytes: &samples, count: samples.count * 2)
    }

    /// Fails if microphone gate starts open on office chatter/clicks, leaks
    /// far-field coworker speech after the 1 s voice hold, or drops/reorders
    /// preroll chunks when resuming from muting drain.
    @Test func microphoneGateHoldsOneSecondThenMutesAndPreservesExactPrerollOnResume() {
        let speech = chunk(3_200)            // ≈ -20 dBFS RMS
        let coworker = chunk(600)            // ≈ -34.7 dBFS RMS (> -50 dBFS peak)
        let click = clickChunk(spike: 6_000) // -14.7 dBFS peak, < -41 dBFS RMS

        var gate = SilenceGate.microphone(hangoverSeconds: 8)
        #expect(!gate.isOpen)
        #expect(gate.admit(coworker).isEmpty)
        #expect(gate.admit(click).isEmpty)
        #expect(!gate.isOpen)
        // Un-evicted preroll frames must not be counted as suppressed.
        #expect(gate.maxSuppressedLevel == 0)

        let opened = gate.admit(speech)
        #expect(gate.phase == .open)
        #expect(opened == [coworker, click, speech])

        // Exactly 25 quiet chunks (1.0 s hold) pass raw; the 25th transitions to `.muting`.
        var holdSent: [Data] = []
        for i in 1...25 {
            let q = chunk(Int16(100 + i))
            let out = gate.admit(q)
            #expect(out == [q])
            holdSent += out
        }
        #expect(gate.phase == .muting)

        // Feed 40 distinguishable quiet/coworker chunks (1.6 s) while muting:
        // first 12 fill preroll, remaining 28 evict as exact digital zeros.
        let mutingInput = (1...40).map { chunk(Int16(500 + $0)) }
        var mutingOut: [Data] = []
        for part in mutingInput { mutingOut += gate.admit(part) }
        #expect(mutingOut.count == 28)
        #expect(mutingOut.allSatisfy { SilenceGate.peak(of: $0) == 0 })
        // Only the 28 evicted chunks (501...528) count toward maxSuppressedLevel, not the 12 in preroll.
        #expect(gate.maxSuppressedLevel == 528)

        // Resuming speech emits the exact last 12 chunks in order + speech, conserving sample timeline.
        let resumed = gate.admit(speech)
        #expect(resumed == Array(mutingInput.suffix(12)) + [speech])
        #expect(holdSent.count + mutingOut.count + resumed.count == 25 + 40 + 1)
    }

    /// Fails if Qwen (3 s) or Gemini (8 s) receives fewer zero-filled drain chunks
    /// than its configured hangover (e.g. if hold or preroll shrinks the silent tail).
    @Test(arguments: [(3.0, 75), (8.0, 200)])
    func microphoneGateEmitsFullZeroHangoverBeforePausing(hangover: Double, expectedZeros: Int) {
        var gate = SilenceGate.microphone(hangoverSeconds: hangover)
        _ = gate.admit(chunk(3_200))
        // Consume 1.0 s hold (25 chunks) + preroll fill (12 chunks) + zero drain.
        var zeroChunks = 0
        for _ in 0..<(25 + 12 + expectedZeros + 10) {
            let out = gate.admit(chunk(400))
            if gate.phase != .open {
                zeroChunks += out.filter { SilenceGate.peak(of: $0) == 0 }.count
            }
            if !gate.isOpen { break }
        }
        #expect(!gate.isOpen)
        #expect(zeroChunks == expectedZeros)
    }

    /// Fails if `measuredBytes` zero-padding dilutes RMS of a short tail speech frame,
    /// if a single-sample click opens the RMS gate, or if `Int16.min` overflows.
    @Test func rmsHandlesExtremeSamplesClicksAndUnpaddedTail() {
        var extremeGate = SilenceGate.microphone(hangoverSeconds: 3)
        _ = extremeGate.admit(chunk(.min))
        #expect(extremeGate.lastLevel == 32_768)

        var clickGate = SilenceGate.microphone(hangoverSeconds: 3)
        #expect(clickGate.admit(clickChunk(spike: 6_000)).isEmpty)
        #expect(clickGate.lastLevel < 300)

        // 20 ms speech (320 samples at 930) zero-padded to 40 ms has full-frame RMS ~658 (< 734),
        // but unpadded RMS 930 (> 734) must still open the microphone gate.
        var samples = [Int16](repeating: 0, count: 640)
        for i in 0..<320 { samples[i] = 930 }
        let paddedTail = Data(bytes: &samples, count: samples.count * 2)
        var gate = SilenceGate.microphone(hangoverSeconds: 3)
        #expect(gate.admit(paddedTail, measuredBytes: 640) == [paddedTail])
        #expect(gate.isOpen)
    }
}
