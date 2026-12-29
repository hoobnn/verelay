//
//  CallAgentTests.swift
//  VerelayTests
//

import Foundation
import os
import Testing
@testable import Verelay

@MainActor
struct CallAgentTests {
    private func config(materials: String = "订单号 A123，明天下午三点送达。") -> CallAgent.Config {
        .init(materials: materials, goal: "确认送货时间",
              theirLanguage: "en", myLanguage: "zh",
              chat: .init(apiKey: "k", model: "m"),
              speech: .init(appID: "", accessToken: "t"),
              speakerID: "S_test")
    }

    /// An agent that never actually replies: the delay outlasts the test.
    private func idleAgent() -> CallAgent {
        let agent = CallAgent()
        agent.replyDelay = .seconds(3_600)
        agent.begin(config())
        return agent
    }

    @Test func parsesTheModelsJSONEvenWithFences() {
        let turn = CallAgent.parseTurn("""
        ```json
        {"say": "It arrives tomorrow at three.", "gloss": "明天三点到。", "hang_up": false}
        ```
        """)
        #expect(turn == .init(say: "It arrives tomorrow at three.", gloss: "明天三点到。", hangsUp: false))
    }

    @Test func plainProseIsSpokenAsItStands() {
        #expect(CallAgent.parseTurn("  Sure, one moment. ").say == "Sure, one moment.")
    }

    @Test(arguments: [
        #"{"say":"Friday","gloss":"周"#, #"{"gloss":"周五","hang_up":false}"#,
        #"[{"say":"Unexpected array"}]"#, "<think>still deciding", "Intro <think>secret</think>",
        "```json\n[{\"say\":\"Unexpected array\"}]\n```",
    ])
    func incompleteOrUnusableTurnsAreNeverSpoken(_ content: String) {
        #expect(CallAgent.parseTurn(content).say.isEmpty)
    }

    @Test func truncatedGenerationCannotBeUsedEvenWhenTheRemainingTextLooksComplete() throws {
        let data = Data(#"{"choices":[{"finish_reason":"length","message":{"content":"Sure."}}]}"#.utf8)
        #expect(throws: ChatCompletionClient.ServiceError.self) {
            try ChatCompletionClient.parseReply(data)
        }
        let partial = Data(#"{"choices":[{"finish_reason":null,"message":{"content":"Maybe."}}]}"#.utf8)
        #expect(throws: ChatCompletionClient.ServiceError.self) {
            try ChatCompletionClient.parseReply(partial)
        }
        #expect(CallAgent.parseTurn("<think>skip</think><think>also skip</think> Yes.").say == "Yes.")
    }

    @Test func promptCarriesGoalMaterialsAndLanguages() {
        let prompt = CallAgent.systemPrompt(config())
        #expect(prompt.contains("确认送货时间"))
        #expect(prompt.contains("订单号 A123"))
        #expect(prompt.contains("英语"))
        #expect(prompt.contains("\"say\""))
        #expect(!prompt.contains("已克隆"))
    }

    @Test func speakingTakesTheCallOverAndStopsTheAgentsAudio() {
        let agent = idleAgent()
        var interrupted = false
        agent.onInterrupt = { interrupted = true }
        agent.noteRemote("When will it arrive?")
        #expect(agent.unansweredForTesting == ["When will it arrive?"])
        agent.noteLocalSpeech()
        #expect(agent.phase == .handedOver)
        #expect(interrupted)
    }

    @Test func whatTheUserSaidIsRememberedForTheHandBack() {
        let agent = idleAgent()
        agent.noteRemote("Is three okay?")
        agent.takeOver()
        agent.noteLocal("Four would be better.")
        #expect(agent.historyForTesting.map(\.content) == ["Is three okay?", "Four would be better."])
        #expect(agent.historyForTesting.map(\.role) == [.user, .assistant])
        agent.handBack()
        #expect(agent.phase == .listening)
        agent.end()
        #expect(agent.phase == .off)
    }

    @Test func aSentenceTranslatedInPartsIsRememberedOnce() {
        let agent = idleAgent()
        agent.takeOver()
        agent.noteLocal("A long", utterance: "s/seg-1")
        agent.noteLocal("A long sentence", utterance: "s/seg-1")
        agent.noteLocal("Next one", utterance: "s/seg-2")
        #expect(agent.historyForTesting.map(\.content) == ["A long sentence", "Next one"])
        agent.end()
    }

    @Test func aRebuiltSessionKeepsTheConversation() {
        let agent = idleAgent()
        agent.noteRemote("Is Friday fine?")
        agent.end()
        agent.begin(config(), resuming: true)
        #expect(agent.unansweredForTesting == ["Is Friday fine?"])
        agent.begin(config())
        #expect(agent.unansweredForTesting.isEmpty)
        agent.end()
    }

    @Test func aCallWeTookOverStaysOursAcrossARebuild() {
        let agent = idleAgent()
        agent.takeOver()
        agent.end()
        agent.end()
        agent.begin(config(), resuming: true)
        #expect(agent.phase == .handedOver)
        agent.end()
        agent.begin(config())
        #expect(agent.phase == .listening)
        agent.end()
    }

    @Test func synthesisLanguagesUseTheServicesCodes() {
        #expect(CallAgent.synthesisLanguage("zh") == "zh-cn")
        #expect(CallAgent.synthesisLanguage("es") == "es-mx")
        #expect(CallAgent.synthesisLanguage("pt") == "pt-br")
        #expect(CallAgent.synthesisLanguage("fr") == nil)
    }

    @Test func editsToTheBriefReachTheRunningCall() {
        let agent = idleAgent()
        agent.updateBrief(materials: "价格 99 元", goal: "改约到周五")
        let prompt = agent.configForTesting.map(CallAgent.systemPrompt) ?? ""
        #expect(prompt.contains("价格 99 元"))
        #expect(prompt.contains("改约到周五"))
        agent.end()
    }

    @Test func theFarEndSpeakingAgainCancelsAPendingReply() {
        let agent = idleAgent()
        agent.noteRemote("Hello?")
        agent.noteRemoteSpeechStarted()
        #expect(agent.phase == .listening)
        // Still owed an answer once they finish.
        #expect(agent.unansweredForTesting == ["Hello?"])
        agent.end()
    }

    @Test func boardEventsReachTheAgent() {
        let model = SubtitleModel()
        model.agent.replyDelay = .seconds(3_600)
        model.agent.begin(config())
        model.observeForAgentForTesting(
            .identified(.init(streamID: "s", itemID: "seg-1"), .transcriptComplete("Hi there")),
            from: .remote
        )
        #expect(model.agent.unansweredForTesting == ["Hi there"])
        model.observeForAgentForTesting(.transcriptDelta("我"), from: .local)
        #expect(model.agent.phase == .handedOver)
        model.agent.end()
    }

    private func pcmChunk(seconds: Double, byte: UInt8 = 0x01) -> Data {
        Data(repeating: byte, count: Int(seconds * 24_000) * 2)
    }

    private func waitUntilMain(
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            do {
                try await clock.sleep(for: .milliseconds(10))
            } catch {
                return condition()
            }
        }
        return condition()
    }

    private func setupAgentModel(
        agent: CallAgent? = nil,
        backend: CallAgent.Backend = .chatAndTTS,
        player: TranslationPlayer
    ) async -> SubtitleModel {
        let resolvedAgent = agent ?? CallAgent()
        var created: SubtitleModel!
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel(agent: resolvedAgent)
            model.agentEnabled = true
            model.agentBackend = backend
            model.myLanguage = "zh"
            model.theirLanguage = "en"
            model.beginForTesting()
            created = model
        }
        await created.beginAgentForTesting(
            chat: .init(apiKey: "k", model: "m"),
            speech: .init(appID: "", accessToken: "t"),
            player: player
        )
        return created
    }

    /// Real `.doubaoRealtime` backend + real `TranslationEventBatcher`:
    /// identified audio bypasses the 16 ms text batcher, so `takeOver()` runs
    /// after chunk 1 opens the user's response and must neither flush nor
    /// retire it.
    @Test func userTakeoverPreservesFirstIdentifiedTranslationSentence() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })
        #expect(model.agent.phase == .listening)

        let batcher = model.makeLocalEventBatcherForTesting()
        let id = TranslationEvent.Identity(streamID: "local-stream", responseID: "resp-1")
        let chunk1 = pcmChunk(seconds: 0.1, byte: 0x11)
        let chunk2 = pcmChunk(seconds: 0.1, byte: 0x22)

        batcher.submit(.identified(id, .responseOpened))
        batcher.submit(.identified(id, .audio(chunk1)))
        batcher.submit(.identified(id, .transcriptDelta("我")))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })

        batcher.submit(.identified(id, .audio(chunk2)))
        batcher.submit(.identified(id, .audioComplete))

        #expect(player.isPlaying)
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
        #expect(queued.withLock { $0 } == [chunk1, chunk2])
    }

    /// Real `.doubaoRealtime` + identified stream: if AI already published text
    /// but its *first* audio chunk arrives *after* user chunk 1 and *before*
    /// batched takeover fires, AI's chunk must be deferred (not overwrite
    /// player ownership), discarded on takeover, and the unheard AI turn withdrawn.
    @Test func userTakeoverPreservesFirstSentenceWhenAgentFirstChunkArrivesLate() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

        // Agent starts a reply (text published, no audio emitted yet).
        realtime.emit(.responseText, text: "Sure, one moment.", final: true, response: "rt-1")
        try #require(await waitUntilMain { model.agent.phase == .speaking })

        let batcher = model.makeLocalEventBatcherForTesting()
        let id = TranslationEvent.Identity(streamID: "local-stream", responseID: "resp-1")
        let userChunk1 = pcmChunk(seconds: 0.1, byte: 0x11)
        let aiFirstChunk = pcmChunk(seconds: 0.1, byte: 0xAB)
        let userChunk2 = pcmChunk(seconds: 0.1, byte: 0x22)

        batcher.submit(.identified(id, .responseOpened))
        batcher.submit(.identified(id, .audio(userChunk1)))
        // AI's first audio chunk arrives while userChunk1 is already playing.
        // Follow with a text update so waiting for it on MainActor proves
        // `aiFirstChunk` was already delivered before takeover fires.
        realtime.emit(.audio, audio: aiFirstChunk, response: "rt-1")
        realtime.emit(.responseText, text: "Sure, one moment. Still here.", final: true, response: "rt-1")
        try #require(await waitUntilMain {
            model.entries.contains { $0.translation == "Sure, one moment. Still here." }
        })

        batcher.submit(.identified(id, .transcriptDelta("我")))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })

        batcher.submit(.identified(id, .audio(userChunk2)))
        batcher.submit(.identified(id, .audioComplete))

        #expect(player.isPlaying)
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
        #expect(queued.withLock { $0 } == [userChunk1, userChunk2])
        #expect(!model.agent.historyForTesting.contains { $0.content.contains("Sure, one moment.") })
        #expect(!model.entries.contains { $0.translation.contains("Sure, one moment.") })
    }

    /// Real `.chatAndTTS` backend + real `TranslationEventBatcher` for
    /// un-identified Doubao translation audio: automatic takeover must not
    /// flush the user's own first chunk.
    @Test func userTakeoverPreservesUnidentifiedTranslationSentence() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let model = await setupAgentModel(backend: .chatAndTTS, player: player)
        defer { model.stop() }
        #expect(model.agent.phase == .listening)

        let batcher = model.makeLocalEventBatcherForTesting()
        let chunk1 = pcmChunk(seconds: 0.1, byte: 0x33)
        let chunk2 = pcmChunk(seconds: 0.1, byte: 0x44)

        batcher.submit(.audio(chunk1))
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })

        batcher.submit(.audio(chunk2))
        batcher.submit(.audioComplete)

        #expect(player.isPlaying)
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
        #expect(queued.withLock { $0 } == [chunk1, chunk2])
    }

    /// Active barge-in while the AI agent has saturated the 15 s player budget:
    /// covers both production pairs (Realtime + identified, Chat+TTS + Doubao),
    /// drops late chunks from the preempted AI turn, and ensures clicking Skip
    /// Translation cannot reopen that retired AI turn.
    @Test func userBargeInDuringFullAgentBacklogPreemptsBothBackends() async throws {
        // Pair 1: Realtime + identified stream (Gemini/OpenAI/Qwen) + Skip guard.
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let realtime = RealtimeAgentFixture()
            let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
            let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
            defer { model.stop() }
            realtime.emit(.ready)
            try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

            let sinkCalls = OSAllocatedUnfairLock(initialState: 0)
            let originalSink = try #require(model.agent.playbackSink)
            let originalEnqueue = originalSink.enqueue
            model.agent.playbackSink = .init(
                enqueue: { pcm, turn, onSettled in
                    let result = originalEnqueue(pcm, turn, onSettled)
                    sinkCalls.withLock { $0 += 1 }
                    return result
                },
                endTurn: originalSink.endTurn,
                interrupt: originalSink.interrupt,
                handBack: originalSink.handBack
            )

            let agentFull = pcmChunk(seconds: 15.0, byte: 0xAA)
            let lateAgent = pcmChunk(seconds: 0.1, byte: 0xBB)
            realtime.emit(.audio, audio: agentFull, response: "rt-full")
            try #require(await waitUntilMain { abs(player.queuedTranslationSeconds - 15.0) < 0.01 })

            let batcher = model.makeLocalEventBatcherForTesting()
            let id = TranslationEvent.Identity(streamID: "local-stream", responseID: "resp-1")
            let userChunk1 = pcmChunk(seconds: 0.1, byte: 0x11)
            let userChunk2 = pcmChunk(seconds: 0.1, byte: 0x22)

            batcher.submit(.identified(id, .responseOpened))
            batcher.submit(.identified(id, .audio(userChunk1)))
            // Late AI chunk arrives before takeover AND even if user skips translation.
            realtime.emit(.audio, audio: lateAgent, response: "rt-full")
            try #require(await waitUntilMain { sinkCalls.withLock { $0 } >= 2 })
            batcher.submit(.speechStarted)
            try #require(await waitUntilMain { model.agent.phase == .handedOver })

            batcher.submit(.identified(id, .audio(userChunk2)))
            batcher.submit(.identified(id, .audioComplete))

            #expect(player.isPlaying)
            #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
            let recorded = queued.withLock { $0 }
            #expect(!recorded.contains(lateAgent))
            #expect(recorded.suffix(2) == [userChunk1, userChunk2])

            // Skipping translation must not un-retire the preempted AI turn.
            model.interruptTranslation()
            let afterSkipCount = queued.withLock { $0.count }
            _ = model.agent.playbackSink?.enqueue(lateAgent, 1, { _ in })
            #expect(queued.withLock { $0.count } == afterSkipCount)
            #expect(player.queuedTranslationSeconds == 0)
        }

        // Pair 2: Chat+TTS + un-identified Doubao stream.
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            model.observeForAgentForTesting(.transcriptComplete("Friday?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0)
            await harness.until { harness.speeches.count == 1 }
            #expect(model.agent.phase == .speaking)

            let agentFull = pcmChunk(seconds: 15.0, byte: 0xCC)
            let lateAgent = pcmChunk(seconds: 0.1, byte: 0xDD)
            harness.speeches[0].onAudio(agentFull)
            #expect(abs(player.queuedTranslationSeconds - 15.0) < 0.01)

            let batcher = model.makeLocalEventBatcherForTesting()
            let userChunk1 = pcmChunk(seconds: 0.1, byte: 0x31)
            let userChunk2 = pcmChunk(seconds: 0.1, byte: 0x32)

            batcher.submit(.audio(userChunk1))
            harness.speeches[0].onAudio(lateAgent)
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })

            batcher.submit(.audio(userChunk2))
            batcher.submit(.audioComplete)

            #expect(player.isPlaying)
            #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
            let recorded = queued.withLock { $0 }
            #expect(!recorded.contains(lateAgent))
            #expect(recorded.suffix(2) == [userChunk1, userChunk2])
        }
    }

    /// Handing back to AI while user's Doubao translation is still draining:
    /// 1. AI audio waits in `pendingAgent` rather than stealing player ownership.
    /// 2. Trailing Doubao `ttsSentenceEnd` audio appends cleanly without
    ///    flushing the draining 3 s user buffer.
    /// 3. If interrupted before promotion, the unheard AI reply is withdrawn;
    ///    otherwise once user audio drains, the queued AI reply plays cleanly.
    @Test func handbackWithDrainingDoubaoPreservesUserTailAndTracksDeferredHeard() async throws {
        // Subcase A: interrupted before promotion -> unheard AI turn withdrawn.
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            let batcher = model.makeLocalEventBatcherForTesting()
            batcher.submit(.audio(pcmChunk(seconds: 3.0, byte: 0x51)))
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })

            model.agent.handBack()
            model.observeForAgentForTesting(.transcriptComplete("Next question?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0)
            await harness.until { harness.speeches.count == 1 }

            let aiChunk = pcmChunk(seconds: 0.2, byte: 0xA1)
            harness.speeches[0].onAudio(aiChunk)
            harness.finishSpeech(0)
            await harness.until { model.agent.phase == .listening }

            // Trailing Doubao chunk arrives while 3 s user audio is still playing.
            let trailingUser = pcmChunk(seconds: 0.1, byte: 0x52)
            batcher.submit(.audio(trailingUser))
            batcher.submit(.audioComplete)
            #expect(abs(player.queuedTranslationSeconds - 3.1) < 0.01)

            // Queued reply stays in history while waiting behind user speech,
            // and is withdrawn if interrupted before promotion.
            #expect(model.agent.historyForTesting.contains { $0.content == "Friday works." })

            // Far end speaks again before AI's queued audio ever entered the player.
            model.observeForAgentForTesting(.speechStarted, from: .remote)
            #expect(!queued.withLock { $0.contains(aiChunk) })
            #expect(!model.agent.historyForTesting.contains { $0.content == "Friday works." })
            #expect(abs(player.queuedTranslationSeconds - 3.1) < 0.01)
        }

        // Subcase B: user audio finishes draining -> queued AI reply plays cleanly.
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            let batcher = model.makeLocalEventBatcherForTesting()
            batcher.submit(.audio(pcmChunk(seconds: 0.05, byte: 0x61)))
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })

            model.agent.handBack()
            model.observeForAgentForTesting(.transcriptComplete("Okay?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0)
            await harness.until { harness.speeches.count == 1 }

            let aiChunk = pcmChunk(seconds: 0.2, byte: 0xA2)
            harness.speeches[0].onAudio(aiChunk)
            harness.finishSpeech(0)
            await harness.until { model.agent.phase == .listening }

            batcher.submit(.audioComplete)
            // Drain user's 50 ms chunk; playback drain promotes queued AI audio.
            for _ in 0..<40 where !queued.withLock({ $0.contains(aiChunk) }) {
                if player.isPlaying { _ = try player.renderOffline(frames: 1024) }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(queued.withLock { $0.contains(aiChunk) })
            // Promotion alone is provisional. An interrupt after playback
            // starts must keep the partially heard turn.
            _ = try player.renderOffline(frames: 1024)
            model.observeForAgentForTesting(.speechStarted, from: .remote)
            #expect(model.agent.historyForTesting.contains { $0.content == "Friday works." })
        }
    }

    /// Consecutive un-identified Doubao sentences must still accumulate in the
    /// player ring so catch-up playback acceleration (1.15x) keeps working.
    @Test func consecutiveUnidentifiedSentencesKeepCatchUpPlaybackRate() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let model = await setupAgentModel(backend: .chatAndTTS, player: player)
        defer { model.stop() }

        let batcher = model.makeLocalEventBatcherForTesting()
        for index in 0..<4 {
            batcher.submit(.audio(pcmChunk(seconds: 1.0, byte: UInt8(0x10 + index))))
            batcher.submit(.audioComplete)
        }
        _ = try player.renderOffline(frames: 512)
        #expect(player.queuedTranslationSeconds > 3.5)
        #expect(player.playbackRateForTesting >= 1.15)
    }

    /// Even after Doubao hits the 15 s backlog limit (setting `suppressResponse`)
    /// and then fails without `.audioComplete`, handing back to AI once the
    /// player drains must still play the AI reply cleanly; conversely, if the
    /// player rejects audio (stopped), the unheard AI turn must be withdrawn.
    @Test func doubaoOverflowFailureDoesNotMuteHandbackAndRejectedAudioWithdrawsTurn() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        batcher.submit(.audio(pcmChunk(seconds: 15.0, byte: 0x55)))
        // Overflow triggers `TranslationPlayer.suppressResponse = true`.
        batcher.submit(.audio(pcmChunk(seconds: 0.2, byte: 0x56)))
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        // Doubao fails mid-sentence without sending `.audioComplete`.
        batcher.submit(.failed("45000000: quota"))

        // Clear the 15 s ring as if it finished playing out.
        player.flush()
        #expect(!player.isPlaying)

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Hello?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }

        let agentReply = pcmChunk(seconds: 0.2, byte: 0x66)
        harness.speeches[0].onAudio(agentReply)
        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }

        #expect(queued.withLock { $0.last } == agentReply)
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
        #expect(model.agent.historyForTesting.contains { $0.content == "Friday works." })

        // Now stop the player so `enqueue` rejects audio: an unheard AI turn
        // must be withdrawn instead of recorded in history.
        player.stop()
        model.observeForAgentForTesting(.transcriptComplete("Still there?"), from: .remote)
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(1, .success(#"{"say":"Never heard.","gloss":"没播出来。","hang_up":false}"#))
        await harness.until { harness.speeches.count == 2 }
        harness.speeches[1].onAudio(pcmChunk(seconds: 0.1, byte: 0x67))
        harness.finishSpeech(1)
        await harness.until { model.agent.phase == .listening }
        #expect(!model.agent.historyForTesting.contains { $0.content == "Never heard." })
    }

    /// Skipping an un-identified sentence must drop late chunks from that
    /// sentence without wedging the next sentence after `.audioComplete`.
    @Test func skippingUnidentifiedSentenceDropsRemainderAndPlaysNextSentence() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let model = await setupAgentModel(backend: .chatAndTTS, player: player)
        defer { model.stop() }

        let batcher = model.makeLocalEventBatcherForTesting()
        let first = pcmChunk(seconds: 0.1, byte: 0x71)
        let dropped = pcmChunk(seconds: 0.1, byte: 0x72)
        let next = pcmChunk(seconds: 0.1, byte: 0x73)

        batcher.submit(.audio(first))
        model.interruptTranslation()
        batcher.submit(.audio(dropped))
        #expect(player.queuedTranslationSeconds == 0)

        batcher.submit(.audioComplete)
        batcher.submit(.audio(next))
        #expect(abs(player.queuedTranslationSeconds - 0.1) < 0.001)
        #expect(queued.withLock { $0 } == [first, next])
    }

    /// Directly verifies `CallAgent.onSpeechEnd` fires both when Chat+TTS fails
    /// after emitting partial audio and when a Realtime turn completes via
    /// `.responseDone` without a prior `.audioComplete`.
    @Test func partialTTSFailureAndRealtimeResponseDoneCloseAgentAudioTurn() async throws {
        // Chat+TTS partial speech failure after heard audio.
        let harness = CallAgentServiceHarness()
        let legacy = harness.agent()
        defer { legacy.end(); harness.cleanUp() }
        legacy.replyDelay = .zero
        legacy.begin(config())
        legacy.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        harness.speeches[0].onAudio(pcmChunk(seconds: 0.05, byte: 0x81))
        harness.finishSpeech(0, .failure(DoubaoVoiceServices.ServiceError(message: "stream lost")))
        await harness.until { if case .failed = legacy.phase { true } else { false } }
        #expect(harness.speechEnds == 1)

        // Realtime `.responseDone` without `.audioComplete`.
        let realtime = RealtimeAgentFixture()
        let rtAgent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        defer { rtAgent.end() }
        var realtimeSpeechEnds = 0
        rtAgent.onSpeechEnd = { realtimeSpeechEnds += 1 }
        var rtConfig = config()
        rtConfig.backend = .doubaoRealtime
        rtAgent.begin(rtConfig)
        realtime.emit(.ready)
        try #require(await waitUntilMain { !rtAgent.isRealtimeConnecting })
        realtime.emit(.responseText, text: "Got it.", final: true, response: "rt-no-end")
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.05, byte: 0x82), response: "rt-no-end")
        realtime.emit(.responseDone, response: "rt-no-end")
        try #require(await waitUntilMain { rtAgent.phase == .listening && realtimeSpeechEnds == 1 })
        #expect(realtimeSpeechEnds == 1)
    }

    /// Reproduces the recursive `os_unfair_lock` scenario: chunk 1 of an active
    /// Chat+TTS reply is deferred while user audio drains, user audio drains
    /// before the async drain callback reaches the router, and chunk 2 of the
    /// same TTS stream synchronously promotes chunk 1. Must not deadlock/crash,
    /// must play chunk 1 then chunk 2 in order, and must keep the turn heard.
    @Test func deferredTTSSecondChunkPromotesChunkOneWithoutRecursiveLock() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        batcher.submit(.audio(pcmChunk(seconds: 0.02, byte: 0x11)))
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        batcher.submit(.audioComplete)

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Ready?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }

        let chunk1 = pcmChunk(seconds: 0.1, byte: 0xA1)
        let chunk2 = pcmChunk(seconds: 0.1, byte: 0xA2)
        // Chunk 1 enters `pendingAgent` while user's 20 ms chunk is still queued.
        harness.speeches[0].onAudio(chunk1)
        #expect(!queued.withLock { $0.contains(chunk1) })

        // Hold back `onPlaybackChange(false)` so the player drains before the
        // router receives the async drain notification (matching the 20 ms
        // status-timer gap in production).
        let routerChange = player.onPlaybackChange
        let drained = OSAllocatedUnfairLock(initialState: false)
        player.onPlaybackChange = { playing in
            if !playing {
                drained.withLock { $0 = true }
                return
            }
            routerChange?(playing)
        }
        for _ in 0..<20 where !drained.withLock({ $0 }) {
            _ = try player.renderOffline(frames: 1024)
        }
        #expect(drained.withLock { $0 })
        #expect(!player.isPlaying)

        // Chunk 2 arrives outside `player.control` while chunk 1 is still in
        // `pendingAgent` and `player.isPlaying == false`, forcing synchronous
        // promotion of chunk 1 inside `enqueueAgentAudio`.
        harness.speeches[0].onAudio(chunk2)
        player.onPlaybackChange = routerChange

        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }
        _ = try player.renderOffline(frames: 1024)
        model.observeForAgentForTesting(.speechStarted, from: .remote)

        let recorded = queued.withLock { $0 }
        #expect(recorded.suffix(2) == [chunk1, chunk2])
        #expect(model.agent.historyForTesting.contains { $0.content == "Friday works." })
    }

    /// User speaking again after an AI partial-TTS `.failed` or `hang_up=true`
    /// `.handedOver` reply whose audio is still queued behind draining user
    /// speech must retire that queued AI reply and withdraw it if unheard.
    @Test func userSpeechAfterAgentFailureOrHangUpRetiresQueuedAgentReply() async throws {
        // Subcase 1: partial TTS failure while queued (`phase == .failed`).
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            let batcher = model.makeLocalEventBatcherForTesting()
            batcher.submit(.audio(pcmChunk(seconds: 0.05, byte: 0x21)))
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })
            batcher.submit(.audioComplete)

            model.agent.handBack()
            model.observeForAgentForTesting(.transcriptComplete("Friday?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0)
            await harness.until { harness.speeches.count == 1 }

            let failedAI = pcmChunk(seconds: 0.2, byte: 0xB1)
            harness.speeches[0].onAudio(failedAI)
            harness.finishSpeech(0, .failure(DoubaoVoiceServices.ServiceError(message: "lost")))
            await harness.until { if case .failed = model.agent.phase { true } else { false } }

            // User speaks again while AI is `.failed`.
            batcher.submit(.transcriptDelta("不，周一"))
            try #require(await waitUntilMain {
                !model.agent.historyForTesting.contains { $0.content == "Friday works." }
            })

            for _ in 0..<20 {
                _ = try player.renderOffline(frames: 1024)
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!queued.withLock { $0.contains(failedAI) })
            #expect(!model.entries.contains { $0.translation == "Friday works." })
        }

        // Subcase 2: `hang_up = true` transitions directly to `.handedOver`.
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            let batcher = model.makeLocalEventBatcherForTesting()
            batcher.submit(.audio(pcmChunk(seconds: 0.05, byte: 0x22)))
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })
            batcher.submit(.audioComplete)

            model.agent.handBack()
            model.observeForAgentForTesting(.transcriptComplete("All set?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0, .success(#"{"say":"Goodbye.","gloss":"再见。","hang_up":true}"#))
            await harness.until { harness.speeches.count == 1 }

            let goodbyeAI = pcmChunk(seconds: 0.2, byte: 0xB2)
            harness.speeches[0].onAudio(goodbyeAI)
            harness.finishSpeech(0)
            await harness.until { model.agent.phase == .handedOver }

            // User adds one more thing before Goodbye ever plays.
            batcher.submit(.transcriptDelta("等等还有一件事"))
            try #require(await waitUntilMain {
                !model.agent.historyForTesting.contains { $0.content == "Goodbye." }
            })

            for _ in 0..<20 {
                _ = try player.renderOffline(frames: 1024)
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!queued.withLock { $0.contains(goodbyeAI) })
            #expect(!model.entries.contains { $0.translation == "Goodbye." })
        }
    }

    /// A fatal socket `.failed` while identified response A is draining and
    /// response B is already opened in `order` must mark both ended so B never
    /// blocks AI playback permanently.
    @Test func fatalTranslationFailureUnblocksQueuedIdentifiedResponsesForAgent() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        let idA = TranslationEvent.Identity(streamID: "s1", responseID: "resp-A")
        let idB = TranslationEvent.Identity(streamID: "s1", responseID: "resp-B")
        batcher.submit(.identified(idA, .responseOpened))
        batcher.submit(.identified(idA, .audio(pcmChunk(seconds: 0.05, byte: 0x31))))
        batcher.submit(.identified(idA, .audioComplete))
        batcher.submit(.identified(idB, .responseOpened))
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        // Fatal socket failure closes stream before resp-B ever receives audio or completion.
        batcher.submit(.failed("insufficient quota"))

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Hello?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }

        let aiChunk = pcmChunk(seconds: 0.2, byte: 0xC1)
        harness.speeches[0].onAudio(aiChunk)
        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }

        for _ in 0..<40 where !queued.withLock({ $0.contains(aiChunk) }) {
            if player.isPlaying { _ = try player.renderOffline(frames: 1024) }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(queued.withLock { $0.contains(aiChunk) })
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.01)
    }

    /// Clicking Skip Translation while an AI reply is still queued behind user
    /// speech must drop its audio AND withdraw the unheard reply from `history`
    /// so the next Chat request does not claim it was already spoken.
    @Test func skipTranslationWithdrawsUnheardQueuedAgentReplyFromHistory() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        batcher.submit(.audio(pcmChunk(seconds: 3.0, byte: 0x41)))
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        batcher.submit(.audioComplete)

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Friday?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }

        let aiChunk = pcmChunk(seconds: 0.2, byte: 0xD1)
        harness.speeches[0].onAudio(aiChunk)
        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }
        #expect(model.agent.historyForTesting.contains { $0.content == "Friday works." })

        // Skip Translation drops both draining user speech and queued AI speech.
        model.interruptTranslation()
        #expect(!queued.withLock { $0.contains(aiChunk) })
        #expect(!model.agent.historyForTesting.contains { $0.content == "Friday works." })
        #expect(!model.entries.contains { $0.translation == "Friday works." })

        model.agent.speakFirst()
        await harness.until { harness.chats.count == 2 }
        #expect(!harness.chats[1].messages.contains { $0.content == "Friday works." })
    }

    /// Switching Realtime `responseID` while the previous turn's audio is still
    /// queued behind draining user speech must retire the old turn's PCM in the
    /// router BEFORE withdrawing it, so withdrawn audio never plays later.
    @Test func realtimeResponseSwitchRetiresUnheardQueuedPreviousTurn() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

        let batcher = model.makeLocalEventBatcherForTesting()
        let id = TranslationEvent.Identity(streamID: "local-stream", responseID: "user-1")
        batcher.submit(.identified(id, .responseOpened))
        batcher.submit(.identified(id, .audio(pcmChunk(seconds: 0.05, byte: 0x51))))
        batcher.submit(.identified(id, .transcriptDelta("我")))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        batcher.submit(.identified(id, .audioComplete))

        // Hand back to a fresh realtime session while user's 50 ms is still draining.
        model.agent.handBack()
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

        let firstAI = pcmChunk(seconds: 0.2, byte: 0xE1)
        let secondAI = pcmChunk(seconds: 0.2, byte: 0xE2)
        realtime.emit(.responseText, text: "First reply.", final: true, response: "rt-1")
        realtime.emit(.audio, audio: firstAI, response: "rt-1")
        realtime.emit(.responseDone, response: "rt-1")
        try #require(await waitUntilMain {
            model.agent.phase == .listening && model.entries.contains { $0.translation == "First reply." }
        })

        // A new response starts while `rt-1` is still unheard in `pendingAgent`.
        realtime.emit(.responseText, text: "Second reply.", final: true, response: "rt-2")
        realtime.emit(.audio, audio: secondAI, response: "rt-2")
        realtime.emit(.responseDone, response: "rt-2")
        try #require(await waitUntilMain {
            model.agent.phase == .listening && model.entries.contains { $0.translation == "Second reply." }
        })

        // Drain user audio; only `rt-2` may play and commit.
        for _ in 0..<40 where !queued.withLock({ $0.contains(secondAI) }) {
            if player.isPlaying { _ = try player.renderOffline(frames: 1024) }
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try player.renderOffline(frames: 1024)
        try #require(await waitUntilMain {
            model.agent.historyForTesting.contains { $0.content == "Second reply." }
        })
        #expect(!queued.withLock { $0.contains(firstAI) })
        #expect(queued.withLock { $0.contains(secondAI) })
        #expect(!model.agent.historyForTesting.contains { $0.content == "First reply." })
        #expect(!model.entries.contains { $0.translation == "First reply." })
    }

    /// Even if an identified provider sends `.audio` without a preceding
    /// `.responseOpened`, the router must still hold `.translation` ownership
    /// so AI audio defers and auto-takeover preserves the user's first chunk.
    @Test func identifiedAudioWithoutResponseOpenedStillOwnsLaneAgainstAgent() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

        let batcher = model.makeLocalEventBatcherForTesting()
        let id = TranslationEvent.Identity(streamID: "qwen-stream", responseID: "resp-no-open")
        let userChunk = pcmChunk(seconds: 0.1, byte: 0x61)
        let aiChunk = pcmChunk(seconds: 0.2, byte: 0xF1)

        // Deliberately omit `.responseOpened`.
        batcher.submit(.identified(id, .audio(userChunk)))
        realtime.emit(.audio, audio: aiChunk, response: "rt-late")
        realtime.emit(.responseText, text: "Late AI.", final: true, response: "rt-late")
        try #require(await waitUntilMain {
            model.entries.contains { $0.translation == "Late AI." }
        })
        #expect(abs(player.queuedTranslationSeconds - 0.1) < 0.001)

        batcher.submit(.identified(id, .transcriptDelta("我")))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })

        #expect(abs(player.queuedTranslationSeconds - 0.1) < 0.001)
        #expect(queued.withLock { $0 } == [userChunk])
        #expect(!model.entries.contains { $0.translation == "Late AI." })
    }

    /// A deferred AI reply that exceeds the 15 s backlog limit must stay bounded
    /// and never leave `TranslationPlayer.suppressResponse` stuck for the next
    /// AI reply.
    @Test func deferredAgentOverflowDoesNotMuteSubsequentAgentTurn() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        batcher.submit(.audio(pcmChunk(seconds: 0.05, byte: 0x71)))
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        batcher.submit(.audioComplete)

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Long answer?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }

        let firstPart = pcmChunk(seconds: 14.9, byte: 0x81)
        let overflowPart = pcmChunk(seconds: 0.2, byte: 0x82)
        let lateSameTurn = pcmChunk(seconds: 0.05, byte: 0x84)
        harness.speeches[0].onAudio(firstPart)
        harness.speeches[0].onAudio(overflowPart)

        // Drain user audio so firstPart promotes while the TTS stream is still open.
        for _ in 0..<40 where !queued.withLock({ $0.contains(firstPart) }) {
            if player.isPlaying { _ = try player.renderOffline(frames: 1024) }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(queued.withLock { $0.contains(firstPart) })
        #expect(!queued.withLock { $0.contains(overflowPart) })

        // Even after promotion, late chunks of that same overflowed turn must
        // stay suppressed (no mid-sentence gap followed by a trailing tail).
        harness.speeches[0].onAudio(lateSameTurn)
        #expect(!queued.withLock { $0.contains(lateSameTurn) })

        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }

        // Drain promoted AI audio, then start a second AI turn.
        player.flush()
        #expect(!player.isPlaying)

        model.agent.speakFirst()
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(1, .success(#"{"say":"Next turn.","gloss":"下一句。","hang_up":false}"#))
        await harness.until { harness.speeches.count == 2 }
        let nextAI = pcmChunk(seconds: 0.2, byte: 0x83)
        harness.speeches[1].onAudio(nextAI)
        harness.finishSpeech(1)
        await harness.until { model.agent.phase == .listening }

        #expect(queued.withLock { $0.last } == nextAI)
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
    }

    /// When the far end interrupts a Realtime reply (`.sourceSpeechStarted`),
    /// late audio/text packets for that canceled `responseID` must stay ignored
    /// instead of reopening the reply in player, board, or history.
    @Test func realtimeSourceSpeechStartedCancelsLatePacketsOfInterruptedResponse() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

        let chunk1 = pcmChunk(seconds: 0.1, byte: 0x91)
        let lateChunk = pcmChunk(seconds: 0.1, byte: 0x92)
        realtime.emit(.responseText, text: "Old reply.", final: true, response: "rt-canceled")
        realtime.emit(.audio, audio: chunk1, response: "rt-canceled")
        try #require(await waitUntilMain { queued.withLock { $0.contains(chunk1) } })

        // Far end interrupts; then late packets of `rt-canceled` arrive.
        realtime.emit(.sourceSpeechStarted)
        realtime.emit(.responseText, text: "Old reply resurfaced.", final: true, response: "rt-canceled")
        realtime.emit(.audio, audio: lateChunk, response: "rt-canceled")
        realtime.emit(.responseDone, response: "rt-canceled")
        // Follow with a marker transcript so waiting proves all late packets processed.
        realtime.emit(.sourceTranscript, text: "New question.", final: true)
        try #require(await waitUntilMain {
            model.agent.historyForTesting.contains { $0.content == "New question." }
        })

        #expect(!queued.withLock { $0.contains(lateChunk) })
        #expect(!model.agent.historyForTesting.contains { $0.content == "Old reply resurfaced." })
        #expect(!model.entries.contains { $0.translation == "Old reply resurfaced." })
    }

    /// A new identified user translation sentence preceded by `.responseOpened`
    /// (standard OpenAI/Gemini/Qwen flow) must still retire queued AI audio in
    /// `pendingAgent` when its first PCM arrives ahead of takeover transcripts.
    @Test func newOpenedIdentifiedSentenceRetiresQueuedAgentReply() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        let idA = TranslationEvent.Identity(streamID: "s1", responseID: "user-A")
        let userA = pcmChunk(seconds: 0.05, byte: 0xA1)
        batcher.submit(.identified(idA, .responseOpened))
        batcher.submit(.identified(idA, .audio(userA)))
        batcher.submit(.identified(idA, .transcriptDelta("第一句")))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        batcher.submit(.identified(idA, .audioComplete))

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Next?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        let aiChunk = pcmChunk(seconds: 0.2, byte: 0xAA)
        harness.speeches[0].onAudio(aiChunk)
        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }

        // User starts a second identified sentence with standard `.responseOpened`
        // before any transcript delta triggers `takeOver()`.
        let idB = TranslationEvent.Identity(streamID: "s1", responseID: "user-B")
        let userB = pcmChunk(seconds: 0.05, byte: 0xA2)
        batcher.submit(.identified(idB, .responseOpened))
        batcher.submit(.identified(idB, .audio(userB)))
        batcher.submit(.identified(idB, .audioComplete))

        // Drain both user sentences; retired AI chunk must never enter player.
        for _ in 0..<40 where player.isPlaying || !queued.withLock({ $0.contains(userB) }) {
            if player.isPlaying { _ = try player.renderOffline(frames: 1024) }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await waitUntilMain {
            !model.agent.historyForTesting.contains { $0.content == "Friday works." }
        })
        #expect(queued.withLock { $0 } == [userA, userB])
        #expect(!model.entries.contains { $0.translation == "Friday works." })
    }

    /// Holding Original Voice (`setHoldsOriginal(true)`) after a partial TTS
    /// failure (`.failed`) or `hang_up = true` (`.handedOver`) must retire any
    /// AI reply still queued behind draining user speech and withdraw it.
    @Test func holdOriginalRetiresQueuedAgentReplyAfterFailureAndHangUp() async throws {
        // Subcase 1: partial TTS failure (`.failed`).
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            let batcher = model.makeLocalEventBatcherForTesting()
            batcher.submit(.audio(pcmChunk(seconds: 0.05, byte: 0xB1)))
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })
            batcher.submit(.audioComplete)

            model.agent.handBack()
            model.observeForAgentForTesting(.transcriptComplete("Friday?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0)
            await harness.until { harness.speeches.count == 1 }
            let failedAI = pcmChunk(seconds: 0.2, byte: 0xC1)
            harness.speeches[0].onAudio(failedAI)
            harness.finishSpeech(0, .failure(DoubaoVoiceServices.ServiceError(message: "lost")))
            await harness.until { if case .failed = model.agent.phase { true } else { false } }

            model.setHoldsOriginal(true)
            #expect(model.holdsOriginal)
            #expect(!model.agent.canHandBack)
            model.agent.handBack()
            model.setHoldsOriginal(false)
            #expect({ if case .failed = model.agent.phase { true } else { false } }())

            for _ in 0..<20 where player.isPlaying {
                _ = try player.renderOffline(frames: 1024)
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!queued.withLock { $0.contains(failedAI) })
            #expect(!model.agent.historyForTesting.contains { $0.content == "Friday works." })
            #expect(!model.entries.contains { $0.translation == "Friday works." })
        }

        // Subcase 2: `hang_up = true` (`.handedOver`).
        do {
            let player = TranslationPlayer(manualRendering: true)
            try player.start(device: nil)
            let queued = OSAllocatedUnfairLock(initialState: [Data]())
            player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

            let harness = CallAgentServiceHarness()
            let agent = harness.agent()
            agent.replyDelay = .zero
            let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
            defer { model.stop(); harness.cleanUp() }

            let batcher = model.makeLocalEventBatcherForTesting()
            batcher.submit(.audio(pcmChunk(seconds: 0.05, byte: 0xB2)))
            batcher.submit(.transcriptDelta("我"))
            try #require(await waitUntilMain { model.agent.phase == .handedOver })
            batcher.submit(.audioComplete)

            model.agent.handBack()
            model.observeForAgentForTesting(.transcriptComplete("Done?"), from: .remote)
            await harness.until { harness.chats.count == 1 }
            harness.finishChat(0, .success(#"{"say":"Goodbye.","gloss":"再见。","hang_up":true}"#))
            await harness.until { harness.speeches.count == 1 }
            let goodbyeAI = pcmChunk(seconds: 0.2, byte: 0xC2)
            harness.speeches[0].onAudio(goodbyeAI)
            harness.finishSpeech(0)
            await harness.until { model.agent.phase == .handedOver }

            model.setHoldsOriginal(true)
            #expect(model.holdsOriginal)
            #expect(!model.agent.canHandBack)
            model.agent.handBack()
            #expect(model.agent.phase == .handedOver)
            model.setHoldsOriginal(false)
            #expect(model.agent.canHandBack)

            for _ in 0..<20 where player.isPlaying {
                _ = try player.renderOffline(frames: 1024)
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!queued.withLock { $0.contains(goodbyeAI) })
            #expect(!model.agent.historyForTesting.contains { $0.content == "Goodbye." })
            #expect(!model.entries.contains { $0.translation == "Goodbye." })
        }
    }

    /// A temporary socket drop on the local Doubao client before `ttsSentenceEnd`
    /// must close the open audio state without flushing queued user PCM, so
    /// handing back to AI plays normally after the user's audio drains even if
    /// the translation socket stays dormant.
    @Test func droppedLocalDoubaoStreamUnblocksHandbackAfterDrain() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        let batcher = model.makeLocalEventBatcherForTesting()
        let doubao = DoubaoTranslationClient(config: .init(
            appID: "app", accessToken: "token", sourceLanguage: "zh", targetLanguage: "en",
            wantsAudio: true
        ), diagnosticLabel: "local-test")
        defer { doubao.close() }
        doubao.onEvent = { [weak batcher] event in batcher?.submit(event) }

        // User speech starts and Doubao delivers audio (Float32 LE @ 24 kHz)
        // without `ttsSentenceEnd`, then the socket drops transiently.
        let floatSamples = [Float](repeating: 0.25, count: 1_200) // 50 ms
        let floatData = floatSamples.withUnsafeBufferPointer { Data(buffer: $0) }
        var userAudioFrame = DoubaoProtocol.Response()
        userAudioFrame.event = 352
        userAudioFrame.data = floatData
        doubao.applyForTesting(userAudioFrame)
        batcher.submit(.transcriptDelta("我"))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        #expect(player.isPlaying)

        // Socket drops before `ttsSentenceEnd`; queued user audio stays intact.
        doubao.socketWillDrop()
        #expect(player.isPlaying)

        // Drain user audio, then hand back to AI without reconnecting Doubao.
        for _ in 0..<20 where player.isPlaying {
            _ = try player.renderOffline(frames: 1024)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!player.isPlaying)

        model.agent.handBack()
        model.observeForAgentForTesting(.transcriptComplete("Still there?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }

        let aiChunk = pcmChunk(seconds: 0.2, byte: 0xD7)
        harness.speeches[0].onAudio(aiChunk)
        harness.finishSpeech(0)
        await harness.until { model.agent.phase == .listening }

        #expect(queued.withLock { $0.last } == aiChunk)
        #expect(abs(player.queuedTranslationSeconds - 0.2) < 0.001)
    }

    @Test func interruptingQueuedChatResponsesWithdrawsOnlyUnrenderedTurns() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        for i in 0..<2 {
            agent.noteRemote("Question \(i)?")
            await harness.until { harness.chats.count == i + 1 }
            harness.finishChat(i, .success("Answer \(i)."))
            await harness.until { harness.speeches.count == i + 1 }
            harness.speeches[i].onAudio(pcmChunk(seconds: 0.3, byte: 0x11))
            harness.finishSpeech(i)
            await harness.until { agent.phase == .listening }
        }
        try #require(model.entries.filter(\.isAgent).count == 2)
        try #require(player.queuedTranslationSeconds > 0.5)
        _ = try player.renderOffline(frames: 1024)
        agent.takeOver()
        #expect(player.queuedTranslationSeconds == 0)
        #expect(model.entries.filter(\.isAgent).map(\.translation) == ["Answer 0."])
        #expect(agent.historyForTesting.map(\.content) == ["Question 0?", "Answer 0.", "Question 1?"])
    }

    @Test func silentFirstDuplicateLeavesTheAudibleReplyAtTheSecondQuestion() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, player: player)
        defer { model.stop(); harness.cleanUp() }
        let id = model.liveSessionID
        for i in 0..<2 {
            model.ingestForTesting(.transcriptComplete("Question \(i)?"))
            model.ingestForTesting(.translationComplete("问题 \(i)？"))
            await harness.until { harness.chats.count == i + 1 }
            harness.finishChat(i, .success("Yes."))
            await harness.until { harness.speeches.count == i + 1 }
            harness.speeches[i].onAudio(pcmChunk(seconds: 0.1, byte: i == 0 ? 0 : 0x11))
            harness.finishSpeech(i)
            await harness.until { agent.phase == .listening }
        }
        let pending = agent.unheardTurns
        try #require(pending.count == 2)
        #expect(pending[0].id != pending[1].id)
        for _ in 0..<30 { _ = try player.renderOffline(frames: 480) }
        let expected = ["问题 0？", "问题 1？", "Yes."]
        // Snapshot before yielding to pending MainActor receipt callbacks.
        #expect(model.boardRecord?.turns.map(\.translation) == expected)
        agent.takeOver()
        #expect(model.entries.filter(\.isAgent).map(\.id) == [pending[1].id])
        #expect(agent.historyForTesting.map(\.content) == ["Question 0?", "Question 1?", "Yes."])
        model.clearEntries()
        #expect(model.history.record(id: id)?.turns.map(\.translation) == expected)
    }

    @Test func archivedWindowPreservesPendingReplyIdentityUntilSettlement() {
        let board = SubtitleBoard(mode: .translate)
        let old = CallAgent.Turn(say: "Yes.", gloss: "", hangsUp: false)
        board.appendAgentTurn(old)
        board.apply(.translationComplete("Next"), from: .remote)
        let current = CallAgent.Turn(say: "Yes.", gloss: "", hangsUp: false)
        board.appendAgentTurn(current)
        for i in 0..<1_200 { board.apply(.translationComplete("Line \(i)"), from: .remote) }

        var revision = old
        revision.say = "Yesterday."
        board.updateAgentTurn(old, to: revision)
        #expect(board.turns.prefix(3).map(\.translation) == ["Yesterday.", "Next", "Yes."])
        let heard = board.turns(excluding: [old.id])
        #expect(heard.prefix(2).map(\.translation) == ["Next", "Yes."])
        board.confirmAgentTurn(current)
        board.withdrawAgentTurn(revision)
        #expect(board.turns == heard)
        #expect(board.entryCount == heard.count)

        for i in 0..<600 { board.apply(.translationComplete("More \(i)"), from: .remote) }
        #expect(!board.entries.contains(where: { $0.isAgent }))
        #expect(board.turns.filter(\.isAgent).map(\.translation) == ["Yes."])
        board.clear()
        let fresh = CallAgent.Turn(say: "Yes.", gloss: "", hangsUp: false)
        board.appendAgentTurn(fresh)
        board.updateAgentTurn(old, to: revision)
        board.withdrawAgentTurn(old)
        #expect(board.turns.map(\.translation) == ["Yes."])
    }

    @Test func clearingWithDuplicateChatRepliesSavesOnlyTheRenderedOccurrence() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }
        let id = model.liveSessionID
        for i in 0..<3 {
            model.ingestForTesting(.transcriptComplete("Question \(i)?"))
            model.ingestForTesting(.translationComplete("问题 \(i)？"))
            await harness.until { harness.chats.count == i + 1 }
            harness.finishChat(i, .success("Yes."))
            await harness.until { harness.speeches.count == i + 1 }
            #expect(agent.unheardTurns.map(\.say) == Array(repeating: "Yes.", count: i + 1))
            harness.speeches[i].onAudio(pcmChunk(seconds: 0.3, byte: 0x11))
            harness.finishSpeech(i)
            await harness.until { agent.phase == .listening }
        }
        try #require(agent.unheardTurns.count == 3)
        _ = try player.renderOffline(frames: 1024)
        #expect(agent.unheardTurns.map(\.say) == ["Yes.", "Yes."])
        model.clearEntries()
        agent.takeOver()
        let saved = try #require(model.history.record(id: id))
        #expect(saved.turns.map(\.translation) == ["问题 0？", "Yes.", "问题 1？", "问题 2？"])
        #expect(agent.unheardTurns.isEmpty)
    }

    @Test(arguments: [false, true])
    func clearingRealtimeBoardSavesOnlyRenderedReplies(rendered: Bool) async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        let id = model.liveSessionID
        realtime.emit(.ready)
        try #require(await waitUntilMain { !agent.isRealtimeConnecting })
        model.ingestForTesting(.transcriptComplete("Friday?"))
        model.ingestForTesting(.translationComplete("星期五？"))
        realtime.emit(.responseText, text: "Confirm", final: false, response: "rt")
        try #require(await waitUntilMain { agent.unheardTurns.map(\.say) == ["Confirm"] })
        let firstID = try #require(agent.unheardTurns.first?.id)
        realtime.emit(.responseText, text: "Confirmed.", final: true, response: "rt")
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.1, byte: 0x22), response: "rt")
        realtime.emit(.responseDone, response: "rt")
        try #require(await waitUntilMain {
            agent.phase == .listening && agent.unheardTurns.map(\.say) == ["Confirmed."]
        })
        #expect(agent.unheardTurns.first?.id == firstID)
        #expect(model.entries.last?.id == firstID)
        if rendered { _ = try player.renderOffline(frames: 1024) }
        model.clearEntries()
        agent.takeOver()
        let saved = try #require(model.history.record(id: id))
        #expect(saved.turns.filter(\.isAgent).map(\.translation) == (rendered ? ["Confirmed."] : []))
        #expect(agent.unheardTurns.isEmpty)
    }

    @Test(arguments: [false, true])
    func realtimeLateResponseIDRetainsBothTextAndAudioIdentity(audioFirst: Bool) async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !agent.isRealtimeConnecting })
        if audioFirst {
            realtime.emit(.audio, audio: pcmChunk(seconds: 0.1))
            try #require(await waitUntilMain { player.isPlaying })
            _ = try player.renderOffline(frames: 1024)
            realtime.emit(.responseText, text: "Yes.", final: true, response: "late")
        } else {
            realtime.emit(.responseText, text: "Yes.", final: true)
            try #require(await waitUntilMain { agent.unheardTurns.count == 1 })
            realtime.emit(.audio, audio: pcmChunk(seconds: 0.1), response: "late")
        }
        realtime.emit(.responseDone, response: "late")
        try #require(await waitUntilMain { agent.phase == .listening })
        agent.takeOver()
        let expected: [String] = audioFirst ? ["Yes."] : []
        #expect(model.entries.map(\.translation) == expected)
        #expect(agent.historyForTesting.map(\.content) == expected)
        #expect(agent.unheardTurns.isEmpty)
    }

    @Test(arguments: [false, true])
    func completedRealtimeResponseSurvivesTakeoverOnlyIfRendered(rendered: Bool) async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !agent.isRealtimeConnecting })

        realtime.emit(.responseText, text: "Confirmed.", final: true, response: "rt")
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.1, byte: 0x22), response: "rt")
        realtime.emit(.audioComplete, response: "rt")
        realtime.emit(.responseDone, response: "rt")
        try #require(await waitUntilMain {
            agent.phase == .listening && player.queuedTranslationSeconds > 0
                && model.entries.contains { $0.isAgent }
        })
        if rendered { _ = try player.renderOffline(frames: 1024) }
        agent.takeOver()
        #expect(player.queuedTranslationSeconds == 0)
        #expect(model.entries.contains { $0.isAgent && $0.translation == "Confirmed." } == rendered)
        #expect(agent.historyForTesting.contains { $0.content == "Confirmed." } == rendered)
    }

    /// Late text/audio packets carrying the `responseID` of an already-completed
    /// Realtime turn (`.responseDone`) must stay ignored even after the far end
    /// speaks again.
    @Test func completedRealtimeResponseIgnoresLatePacketsAfterRemoteSpeech() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [Data]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm) } }

        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        try #require(await waitUntilMain { !model.agent.isRealtimeConnecting })

        let chunk = pcmChunk(seconds: 0.1, byte: 0xE7)
        realtime.emit(.responseText, text: "All confirmed.", final: true, response: "rt-done")
        realtime.emit(.audio, audio: chunk, response: "rt-done")
        realtime.emit(.audioComplete, response: "rt-done")
        realtime.emit(.responseDone, response: "rt-done")
        try #require(await waitUntilMain { player.queuedTranslationSeconds > 0 })
        _ = try player.renderOffline(frames: 1024)
        try #require(await waitUntilMain {
            model.agent.phase == .listening
                && model.agent.historyForTesting.contains { $0.content == "All confirmed." }
        })

        // Far end speaks again, followed by stray late packets for `rt-done`.
        realtime.emit(.sourceSpeechStarted)
        realtime.emit(.responseText, text: "All confirmed.", final: true, response: "rt-done")
        realtime.emit(.audio, audio: chunk, response: "rt-done")
        realtime.emit(.responseDone, response: "rt-done")
        realtime.emit(.sourceTranscript, text: "Thanks.", final: true)
        try #require(await waitUntilMain {
            model.agent.historyForTesting.contains { $0.content == "Thanks." }
        })

        #expect(queued.withLock { $0 } == [chunk])
        #expect(model.agent.historyForTesting.filter { $0.content == "All confirmed." }.count == 1)
    }

    /// Muting and restoring local translation volume after a Chat failure must
    /// keep `.failed` intact so handing back to AI still retries the owed reply.
    @Test func muteAndRestoreAfterChatFailureStillRetriesOnHandBack() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player)
        defer { model.stop(); harness.cleanUp() }

        model.observeForAgentForTesting(.transcriptComplete("Friday?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0, .failure(ChatCompletionClient.ServiceError(message: "chat timeout")))
        await harness.until { if case .failed = model.agent.phase { true } else { false } }

        SubtitleModel.withTemporaryDefaults {
            model.localTranslationVolume = 0
            model.localTranslationVolume = 1
        }
        #expect({ if case .failed = model.agent.phase { true } else { false } }())

        model.agent.handBack()
        await harness.until { harness.chats.count == 2 }
        #expect(model.agent.phase == .thinking)
    }

    /// Repeatedly races player drain against `enqueueAgentAudio` for chunk 2
    /// while chunk 1 is queued in `pendingAgent`, verifying chunk 2 never
    /// overtakes chunk 1 even if the render thread drains mid-call.
    @Test func concurrentDrainAndSecondAgentChunkPreservesStrictOrder() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let router = ResponseAudioRouter(player: player)
        let order = OSAllocatedUnfairLock(initialState: [UInt8]())
        player.onTranslationAcceptedForTesting = { pcm in
            if let tag = pcm.first { order.withLock { $0.append(tag) } }
        }
        let userChunk = pcmChunk(seconds: 0.01, byte: 0x01)
        let aiChunk1 = pcmChunk(seconds: 0.01, byte: 0x02)
        let aiChunk2 = pcmChunk(seconds: 0.01, byte: 0x03)

        for turn in 1...120 {
            order.withLock { $0.removeAll() }
            router.enqueueUnidentified(userChunk)
            router.endTranslationAudio(entireStream: true)
            let d1 = router.enqueueAgentAudio(aiChunk1, turn: turn) { _ in }
            #expect(d1 == .queued)

            // Race offline rendering on a background task against chunk 2.
            let renderTask = Task.detached {
                while player.isPlaying {
                    _ = try? player.renderOffline(frames: 256)
                }
            }
            _ = router.enqueueAgentAudio(aiChunk2, turn: turn) { _ in }
            router.agentSpeechEnded(turn: turn)
            await renderTask.value

            for _ in 0..<40 where order.withLock({ $0.count }) < 3 {
                if player.isPlaying { _ = try player.renderOffline(frames: 512) }
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(order.withLock { $0 } == [0x01, 0x02, 0x03])
            player.flush()
        }
    }

    /// A Chat+TTS audio callback suspended across `stop()` + audio-route
    /// rebuild (which installs a fresh `ResponseAudioRouter` with
    /// `retiredAgentTurn == 0`) must be rejected by the playback generation
    /// token and never speak withdrawn PCM into the rebuilt player.
    @Test func staleAgentCallbackAfterRebuildCannotSpeakIntoNewPlayer() async throws {
        let player1 = TranslationPlayer(manualRendering: true)
        try player1.start(device: nil)
        let player2 = TranslationPlayer(manualRendering: true)
        try player2.start(device: nil)
        let queued2 = OSAllocatedUnfairLock(initialState: [Data]())
        player2.onTranslationAcceptedForTesting = { pcm in queued2.withLock { $0.append(pcm) } }

        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, backend: .chatAndTTS, player: player1)
        defer { model.stop(); harness.cleanUp() }

        // Start a Chat+TTS reply on session 1 and capture both the TTS callback
        // and the session-1 playback sink (simulating a worker thread that
        // already passed `audioState.active` just before `stop()`).
        let staleSink = try #require(model.agent.playbackSink)
        model.observeForAgentForTesting(.transcriptComplete("Friday?"), from: .remote)
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        let staleOnAudio = harness.speeches[0].onAudio

        // Stop & rebuild with a brand-new player/router (`retiredAgentTurn == 0`).
        model.stop()
        #expect(!model.agent.historyForTesting.contains { $0.content == "Friday works." })
        SubtitleModel.withTemporaryDefaults {
            model.beginForTesting()
        }
        await model.beginAgentForTesting(
            chat: .init(apiKey: "k", model: "m"),
            speech: .init(appID: "", accessToken: "t"),
            player: player2,
            resuming: true
        )

        // The suspended old callback and old sink resume now against `player2`.
        let stalePCM = pcmChunk(seconds: 0.2, byte: 0xEE)
        let delivery = staleSink.enqueue(stalePCM, 1) { _ in }
        staleOnAudio(stalePCM)
        #expect(delivery == .rejected)
        #expect(queued2.withLock { $0 }.isEmpty)
        #expect(player2.queuedTranslationSeconds == 0)

        // Meanwhile the rebuilt session's own reply plays cleanly into `player2`.
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(1, .success(#"{"say":"Rebuilt reply.","gloss":"重建回复。","hang_up":false}"#))
        await harness.until { harness.speeches.count == 2 }
        let freshPCM = pcmChunk(seconds: 0.2, byte: 0x55)
        harness.speeches[1].onAudio(freshPCM)
        harness.finishSpeech(1)
        await harness.until { model.agent.phase == .listening }

        #expect(queued2.withLock { $0 } == [freshPCM])
        #expect(abs(player2.queuedTranslationSeconds - 0.2) < 0.001)
    }

    @Test func skipBeforeFirstChatChunkWithdrawsUnheardSpeech() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        agent.replyDelay = .zero
        let model = await setupAgentModel(agent: agent, player: player)
        defer { model.stop(); harness.cleanUp() }
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        try #require(agent.phase == .speaking && model.entries.contains { $0.translation == "Friday works." })
        model.interruptTranslation()
        harness.speeches[0].onAudio(pcmChunk(seconds: 0.20, byte: 0x33))
        harness.finishSpeech(0)
        await harness.until { agent.phase == .listening }
        #expect(player.queuedTranslationSeconds == 0)
        #expect(!agent.historyForTesting.contains { $0.content == "Friday works." })
        #expect(!model.entries.contains { $0.translation == "Friday works." })

        agent.noteRemote("And Saturday?")
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(1, .success(#"{"say":"Saturday too.","gloss":"","hang_up":false}"#))
        await harness.until { harness.speeches.count == 2 }
        harness.speeches[1].onAudio(pcmChunk(seconds: 0.1, byte: 0x55))
        harness.finishSpeech(1)
        await harness.until { agent.phase == .listening }
        #expect(player.queuedTranslationSeconds == 0.1)
        #expect(agent.historyForTesting.last?.content == "Saturday too.")
    }

    @Test func skipBeforeFirstRealtimeChunkWithdrawsUnheardSpeech() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        realtime.emit(.ready)
        realtime.emit(.responseText, text: "Already on screen.", final: true, response: "a")
        try #require(await waitUntilMain { agent.phase == .speaking && model.entries.contains { $0.translation == "Already on screen." } })
        model.interruptTranslation()
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.20, byte: 0x33), response: "a")
        realtime.emit(.responseDone, response: "a")
        try #require(await waitUntilMain { agent.phase == .listening })
        #expect(player.queuedTranslationSeconds == 0)
        #expect(!agent.historyForTesting.contains { $0.content == "Already on screen." })
        #expect(!model.entries.contains { $0.translation == "Already on screen." })

        realtime.emit(.sourceSpeechStarted)
        realtime.emit(.responseText, text: "Next reply.", final: true, response: "b")
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.1, byte: 0x55), response: "b")
        realtime.emit(.responseDone, response: "b")
        try #require(await waitUntilMain { player.queuedTranslationSeconds == 0.1 })
        _ = try player.renderOffline(frames: 1024)
        try #require(await waitUntilMain { agent.historyForTesting.last?.content == "Next reply." })
    }

    /// Qwen supports concurrent responses and keeps untagged frames on its
    /// fallback path. An untagged audio.done must not close another response.
    @Test func unidentifiedAudioEndLeavesOtherResponsesOpen() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [UInt8]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm.first!) } }
        let path = TranslationPlaybackPath()
        path.install(player)
        defer { path.stop() }
        let batcher = TranslationEventBatcher(
            label: "com.ikuyu.verelay.test-qwen",
            deliver: { _ in },
            deliverAudio: { path.enqueue($0) },
            audioEvent: { path.audioEvent($0) }
        )
        let qwen = QwenTranslationClient(config: .init(
            apiKey: "fixture", workspaceID: "fixture", targetLanguage: "en", wantsAudio: true
        ))
        qwen.onEvent = { batcher.submit($0) }
        func send(_ frame: [String: Any]) throws {
            let json = try JSONSerialization.data(withJSONObject: frame)
            qwen.receiveFrameForTesting(String(decoding: json, as: UTF8.self))
        }
        let first = pcmChunk(seconds: 0.05, byte: 0x11)
        let second = pcmChunk(seconds: 0.10, byte: 0x22)
        try send(["type": "response.created", "response": ["id": "A"]])
        try send(["type": "response.audio.delta", "response_id": "A", "delta": first.base64EncodedString()])
        try send(["type": "response.created", "response": ["id": "B"]])
        try send(["type": "response.audio.done"])
        try send(["type": "response.done", "response": ["id": "A", "status": "completed"]])
        try send(["type": "response.audio.delta", "response_id": "B", "delta": second.base64EncodedString()])
        try send(["type": "response.audio.done", "response_id": "B"])
        for _ in 0..<20 where queued.withLock({ $0.count }) < 2 {
            _ = try player.renderOffline(frames: 1024)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(queued.withLock { $0 } == [0x11, 0x22])
    }

    /// A translation with no audio of its own must not flush the agent's output.
    @Test func cancellingSilentQwenResponsePreservesAgentAudio() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        let batcher = model.makeLocalEventBatcherForTesting()
        let qwen = QwenTranslationClient(config: .init(
            apiKey: "fixture", workspaceID: "fixture", targetLanguage: "en", wantsAudio: true
        ))
        qwen.onEvent = { batcher.submit($0) }
        realtime.emit(.ready)
        realtime.emit(.responseText, text: "Continue.", final: true, response: "rt")
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.75, byte: 0x33), response: "rt")
        try #require(await waitUntilMain { player.queuedTranslationSeconds == 0.75 })
        qwen.receiveFrameForTesting(#"{"type":"response.created","response":{"id":"silent"}}"#)
        try #require(player.queuedTranslationSeconds == 0.75)
        qwen.receiveFrameForTesting(#"{"type":"response.done","response":{"id":"silent","status":"cancelled","output":[]}}"#)
        #expect(player.queuedTranslationSeconds == 0.75)
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.25, byte: 0x44), response: "rt")
        realtime.emit(.responseDone, response: "rt")
        try #require(await waitUntilMain { agent.phase == .listening })
        #expect(player.queuedTranslationSeconds == 1)
    }

    @Test func delayedDoubaoTranslationAfterHandBackIsRememberedWithoutTakingOver() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let model = await setupAgentModel(backend: .chatAndTTS, player: player)
        defer { model.stop() }
        let batcher = model.makeLocalEventBatcherForTesting()
        var segmenter = DoubaoSegmenter(translates: true)
        segmenter.reset(streamID: "local")
        let first = segmenter.beginSource(at: 1000, speakerChanged: false)
            + segmenter.endSource("你好。", at: 2000)
        first.forEach { batcher.submit($0) }
        batcher.submit(.audio(pcmChunk(seconds: 0.1, byte: 0x11)))
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
        model.agent.handBack()
        let late = segmenter.beginTranslation(at: 1000)
            + segmenter.endTranslation("Hello.", at: 2000)
        late.forEach { batcher.submit($0) }
        try #require(await waitUntilMain { model.agent.historyForTesting.last?.content == "Hello." })
        #expect(model.agent.phase == .listening)

        let next = segmenter.beginSource(at: 3000, speakerChanged: false)
            + segmenter.endSource("再见。", at: 4000)
        next.forEach { batcher.submit($0) }
        try #require(await waitUntilMain { model.agent.phase == .handedOver })
    }

    /// The user's response is open before handback. Its final text can be
    /// delivered on the main actor before or after the first audio chunk.
    @Test(arguments: [false, true])
    func handBackBeforeFirstUserPCMPlaysTranslationBeforeAgent(lateText: Bool) async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let queued = OSAllocatedUnfairLock(initialState: [UInt8]())
        player.onTranslationAcceptedForTesting = { pcm in queued.withLock { $0.append(pcm.first!) } }
        let realtime = RealtimeAgentFixture()
        let agent = CallAgent(services: .init(makeRealtime: { _ in realtime }))
        let model = await setupAgentModel(agent: agent, backend: .doubaoRealtime, player: player)
        defer { model.stop() }
        let batcher = model.makeLocalEventBatcherForTesting()
        let id = TranslationEvent.Identity(streamID: "s", responseID: "user")
        realtime.emit(.ready)
        try #require(await waitUntilMain { !agent.isRealtimeConnecting })
        batcher.submit(.speechStarted)
        try #require(await waitUntilMain { agent.phase == .handedOver })
        batcher.submit(.identified(id, .responseOpened))
        if !lateText {
            batcher.submit(.identified(id, .translationComplete("Hello.")))
            try #require(await waitUntilMain { agent.historyForTesting.contains { $0.content == "Hello." } })
        }
        agent.handBack()
        realtime.emit(.ready)
        try #require(await waitUntilMain { !agent.isRealtimeConnecting })
        realtime.emit(.responseText, text: "Friday works.", final: true, response: "rt")
        realtime.emit(.audio, audio: pcmChunk(seconds: 0.20, byte: 0x22), response: "rt")
        realtime.emit(.responseDone, response: "rt")
        try #require(await waitUntilMain {
            agent.phase == .listening && model.entries.contains { $0.translation == "Friday works." }
        })
        #expect(player.queuedTranslationSeconds == 0)
        batcher.submit(.identified(id, .audio(pcmChunk(seconds: 0.05, byte: 0x11))))
        batcher.submit(.identified(id, .audioComplete))
        if lateText {
            batcher.submit(.identified(id, .translationComplete("Hello.")))
            try #require(await waitUntilMain { agent.historyForTesting.contains { $0.content == "Hello." } })
            #expect(agent.phase == .listening)
        }
        for _ in 0..<15 where queued.withLock({ $0 }) != [0x11, 0x22] {
            _ = try player.renderOffline(frames: 1024)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(queued.withLock { $0 } == [0x11, 0x22])
        _ = try player.renderOffline(frames: 1024)
        try #require(await waitUntilMain { agent.historyForTesting.last?.content == "Friday works." })
        let next = TranslationEvent.Identity(streamID: "s", responseID: "next")
        batcher.submit(.identified(next, .translationComplete("One more thing.")))
        try #require(await waitUntilMain { agent.phase == .handedOver })
    }
}

/// The continuations deliberately ignore cancellation until released. This
/// catches stale provider callbacks even when a backend finishes late.
@MainActor
private final class CallAgentServiceHarness {
    struct Chat {
        var messages: [ChatCompletionClient.Message]
        var continuation: CheckedContinuation<String, any Error>?
    }
    struct Speech {
        var text: String
        var speaker: String
        var language: String?
        var onAudio: @Sendable (Data) -> Void
        var continuation: CheckedContinuation<Void, any Error>?
    }
    var chats: [Chat] = []
    var speeches: [Speech] = []
    var delays: [CheckedContinuation<Void, any Error>?] = []
    var cancelledChats: Set<Int> = []
    var cancelledSpeeches: Set<Int> = []
    var cancelledDelays: Set<Int> = []
    var turns: [CallAgent.Turn] = []
    var withdrawn: [CallAgent.Turn] = []
    var interruptions = 0
    var speechEnds = 0
    let audio = OSAllocatedUnfairLock(initialState: Data())

    func agent() -> CallAgent {
        let agent = CallAgent(services: .init(
            complete: { [self] messages, _ in try await chat(messages) },
            synthesize: { [self] text, speaker, language, _, onAudio in
                try await speech(text, speaker: speaker, language: language, onAudio: onAudio)
            },
            sleep: { [self] _ in try await delay() }
        ))
        agent.onTurn = { [self] in turns.append($0) }
        agent.onTurnWithdrawn = { [self] in withdrawn.append($0) }
        agent.onInterrupt = { [self] in interruptions += 1 }
        agent.onSpeechEnd = { [self] in speechEnds += 1 }
        let audio = audio
        agent.onAudio = { data in audio.withLock { $0.append(data) } }
        return agent
    }

    private func chat(_ messages: [ChatCompletionClient.Message]) async throws -> String {
        let index = chats.count
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                chats.append(Chat(messages: messages, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [self] in cancelledChats.insert(index) }
        }
    }

    private func speech(_ text: String, speaker: String, language: String?,
                        onAudio: @escaping @Sendable (Data) -> Void) async throws {
        let index = speeches.count
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                speeches.append(Speech(text: text, speaker: speaker, language: language,
                                       onAudio: onAudio, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [self] in cancelledSpeeches.insert(index) }
        }
    }

    private func delay() async throws {
        let index = delays.count
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in delays.append(continuation) }
        } onCancel: {
            Task { @MainActor [self] in cancelledDelays.insert(index) }
        }
    }

    func releaseDelay(_ index: Int) {
        let continuation = delays[index]
        delays[index] = nil
        continuation?.resume()
    }

    func finishChat(_ index: Int, _ result: Result<String, any Error> = .success(
        #"{"say":"Friday works.","gloss":"周五可以。","hang_up":false}"#
    )) {
        let continuation = chats[index].continuation
        chats[index].continuation = nil
        continuation?.resume(with: result)
    }

    func finishSpeech(_ index: Int, _ result: Result<Void, any Error> = .success(())) {
        let continuation = speeches[index].continuation
        speeches[index].continuation = nil
        continuation?.resume(with: result)
    }

    func cleanUp() {
        for index in delays.indices {
            delays[index]?.resume(throwing: CancellationError())
            delays[index] = nil
        }
        for index in chats.indices { finishChat(index, .failure(CancellationError())) }
        for index in speeches.indices { finishSpeech(index, .failure(CancellationError())) }
    }

    /// Actor turns, rather than elapsed time, advance each controlled request.
    func until(_ predicate: () -> Bool) async {
        for _ in 0..<10_000 {
            if predicate() { return }
            await Task.yield()
        }
        Issue.record("controlled agent operation did not reach its expected state")
    }

    func drain() async { for _ in 0..<30 { await Task.yield() } }
}

@MainActor
struct CallAgentLifecycleTests {
    private func config() -> CallAgent.Config {
        .init(materials: "Friday delivery, order A123", goal: "Confirm delivery",
              theirLanguage: "en", myLanguage: "zh", chat: .init(apiKey: "test", model: "test"),
              speech: .init(appID: "test", accessToken: "test"), speakerID: "S_test")
    }

    @Test func longChatKeepsRecentPairsAndManualCorrectionsWithinBudget() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        var settings = config()
        settings.materials = "Order #42" + String(repeating: "资料", count: 10_000) + "Only on Friday"
        agent.begin(settings)
        agent.takeOver()
        agent.noteRemote("What time?")
        agent.noteLocal("Change it", utterance: "one")
        agent.noteLocal("Change it to four.", utterance: "one")
        agent.handBack()
        for i in 0..<24 {
            agent.noteRemote("Question \(i)")
            await harness.until { harness.chats.count == i + 1 }
            harness.finishChat(i)
            await harness.until { harness.speeches.count == i + 1 }
            harness.speeches[i].onAudio(Data([1, 2]))
            harness.finishSpeech(i)
            await harness.until { agent.phase == .listening }
        }
        let messages = try #require(harness.chats.last?.messages)
        #expect(messages.count == 42)
        #expect(messages.first?.content.contains("Order #42") == true)
        #expect(messages.first?.content.contains("Only on Friday") == true)
        #expect(messages.first?.content.contains("Change it to four.") == true)
        #expect(messages[1].role == .user)
        #expect(messages[1].content == "Question 3")
        #expect(messages.last?.content == "Question 23")
        #expect(messages[0].content.utf8.count < 20_000)
        #expect(agent.historyForTesting.count == 50)

        agent.noteRemote("Order #42 " + String(repeating: "你好", count: 4_000) + "When can it arrive?")
        await harness.until { harness.chats.count == 25 }
        let long = try #require(harness.chats.last?.messages.last)
        #expect(long.role == .user)
        #expect(long.content.utf8.count <= 4_000)
        #expect(long.content.hasPrefix("Order #42 "))
        #expect(long.content.hasSuffix("When can it arrive?"))
        #expect(!long.content.contains("�"))
    }

    @Test func incompleteChatReplyFailsBeforeSpeechAndCanBeRetried() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Does Friday work?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0, .success(#"{"say":"Friday is"#))
        await harness.until {
            if case .failed = agent.phase { return true }
            return false
        }
        #expect(harness.speeches.isEmpty)
        #expect(agent.historyForTesting.map(\.content) == ["Does Friday work?"])
        agent.handBack()
        await harness.until { harness.chats.count == 2 }
        #expect(harness.chats[1].messages.last?.content == "Does Friday work?")
    }

    @Test func automaticReplyRunsChatAndSpeechThenReturnsToListening() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.begin(config())
        agent.noteRemote("Does Friday work?")
        await harness.until { harness.delays.count == 1 }
        harness.releaseDelay(0)
        await harness.until { harness.chats.count == 1 }
        #expect(agent.phase == .thinking)
        #expect(harness.chats[0].messages.map(\.role) == [.system, .user])
        #expect(harness.chats[0].messages.last?.content == "Does Friday work?")
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        #expect(agent.phase == .speaking)
        #expect(harness.speeches[0].speaker == "S_test")
        #expect(harness.speeches[0].language == "en")
        harness.speeches[0].onAudio(Data([1, 2, 3, 4]))
        harness.finishSpeech(0)
        await harness.until { agent.phase == .listening }
        #expect(harness.audio.withLock { $0 } == Data([1, 2, 3, 4]))
        #expect(harness.turns.map(\.say) == ["Friday works."])
        #expect(harness.speechEnds == 1)
        #expect(agent.historyForTesting.map(\.content) == ["Does Friday work?", "Friday works."])
    }

    @Test func continuingRemoteSpeechCancelsThePauseAndAnswersAllSentencesTogether() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.begin(config())
        agent.noteRemote("First question.")
        await harness.until { harness.delays.count == 1 }
        agent.noteRemoteSpeechStarted()
        harness.releaseDelay(0)
        await harness.drain()
        #expect(harness.chats.isEmpty)
        agent.noteRemote("And a second question.")
        await harness.until { harness.delays.count == 2 }
        harness.releaseDelay(1)
        await harness.until { harness.chats.count == 1 }
        #expect(harness.chats[0].messages.last?.content == "First question. And a second question.")
        #expect(harness.cancelledDelays.contains(0))
    }

    @Test func remoteInterruptDuringThinkingCancelsTheOldRequestAndKeepsItsContext() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("First question.")
        await harness.until { harness.chats.count == 1 }
        agent.noteRemoteSpeechStarted()
        agent.noteRemote("More detail.")
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(0)
        await harness.drain()
        #expect(harness.speeches.isEmpty)
        #expect(harness.cancelledChats.contains(0))
        #expect(harness.chats[1].messages.filter { $0.role == .user }.map(\.content)
                == ["First question.", "More detail."])
    }

    @Test func remoteInterruptStopsLateAudioButKeepsAnAlreadyHeardTurn() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        harness.speeches[0].onAudio(Data([1, 2]))
        agent.noteRemoteSpeechStarted()
        harness.speeches[0].onAudio(Data([3, 4]))
        harness.finishSpeech(0)
        await harness.drain()
        #expect(harness.audio.withLock { $0 } == Data([1, 2]))
        #expect(harness.interruptions == 1)
        #expect(harness.cancelledSpeeches.contains(0))
        #expect(harness.withdrawn.isEmpty)
        #expect(agent.historyForTesting.last?.content == "Friday works.")
        #expect(agent.phase == .listening)
        #expect(harness.speechEnds == 0)
    }

    @Test func userTakeoverWithdrawsUnheardSpeechImmediatelyAndHandBackKeepsHistory() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        agent.noteLocalSpeech()
        #expect(agent.phase == .handedOver)
        #expect(harness.withdrawn.count == 1)
        #expect(agent.historyForTesting.map(\.content) == ["Friday?"])
        agent.noteLocal("Saturday is better.", utterance: "local-1")
        agent.noteRemote("Saturday at three?")
        agent.handBack()
        await harness.until { harness.chats.count == 2 }
        #expect(harness.chats[1].messages.dropFirst().map(\.content)
                == ["Friday?", "Saturday is better.", "Saturday at three?"])
        harness.speeches[0].onAudio(Data([1, 2]))
        harness.finishSpeech(0, .failure(CancellationError()))
        await harness.drain()
        #expect(harness.audio.withLock { $0 }.isEmpty)
        #expect(harness.withdrawn.count == 1)
    }

    @Test func rebuildingDirectlyCancelsOldSpeechAndItsLateCompletionCannotRemoveTheNewTurn() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Old question")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        agent.begin(config())
        await harness.drain()
        #expect(harness.cancelledSpeeches.contains(0))
        agent.noteRemote("New question")
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(1)
        await harness.until { harness.speeches.count == 2 }
        harness.speeches[0].onAudio(Data([1, 2]))
        harness.finishSpeech(0)
        await harness.drain()
        #expect(harness.audio.withLock { $0 }.isEmpty)
        #expect(agent.historyForTesting.map(\.content) == ["New question", "Friday works."])
        #expect(agent.phase == .speaking)
    }

    @Test func stoppedThinkingIsCancelledAndResumeRetriesTheOwedReply() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Please confirm.")
        await harness.until { harness.chats.count == 1 }
        agent.end()
        #expect(agent.phase == .off)
        agent.begin(config(), resuming: true)
        await harness.until { harness.chats.count == 2 }
        #expect(harness.cancelledChats.contains(0))
        #expect(harness.chats[1].messages.last?.content == "Please confirm.")
        harness.finishChat(0)
        await harness.drain()
        #expect(harness.speeches.isEmpty)
    }

    @Test func chatAndUnheardSpeechFailuresCanBeRetriedWithoutPhantomTurns() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0, .failure(ChatCompletionClient.ServiceError(message: "chat unavailable")))
        await harness.until { if case .failed = agent.phase { true } else { false } }
        agent.handBack()
        await harness.until { harness.chats.count == 2 }
        harness.finishChat(1)
        await harness.until { harness.speeches.count == 1 }
        harness.finishSpeech(0, .failure(DoubaoVoiceServices.ServiceError(message: "speech unavailable")))
        await harness.until { if case .failed = agent.phase { true } else { false } }
        #expect(harness.withdrawn.count == 1)
        #expect(agent.historyForTesting.map(\.content) == ["Friday?"])
        agent.handBack()
        await harness.until { harness.chats.count == 3 }
        harness.finishChat(2)
        await harness.until { harness.speeches.count == 2 }
        harness.speeches[1].onAudio(Data([1, 2]))
        harness.finishSpeech(1)
        await harness.until { agent.phase == .listening }
        #expect(agent.historyForTesting.map(\.content) == ["Friday?", "Friday works."])
        #expect(harness.withdrawn.count == 1)
    }

    @Test func openingCanFinishTheConversationWithoutWaitingForRemoteSpeech() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.begin(config())
        agent.speakFirst()
        await harness.until { harness.chats.count == 1 }
        #expect(harness.chats[0].messages.last?.content == CallAgent.openingCue)
        harness.finishChat(0, .success(#"{"say":"Goodbye.","gloss":"再见。","hang_up":true}"#))
        await harness.until { harness.speeches.count == 1 }
        harness.speeches[0].onAudio(Data([1, 2]))
        harness.finishSpeech(0)
        await harness.until { agent.phase == .handedOver }
        #expect(harness.speechEnds == 1)
    }

    @Test func endingUnheardSpeechInterruptsAndLeavesTheReplyOwedAcrossResume() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        agent.end()
        #expect(harness.interruptions == 1)
        #expect(harness.withdrawn.count == 1)
        #expect(agent.historyForTesting.map(\.content) == ["Friday?"])
        agent.begin(config(), resuming: true)
        await harness.until { harness.chats.count == 2 }
        harness.speeches[0].onAudio(Data([1, 2]))
        harness.finishSpeech(0, .failure(CancellationError()))
        await harness.drain()
        #expect(harness.audio.withLock { $0 }.isEmpty)
        #expect(harness.chats[1].messages.last?.content == "Friday?")
        #expect(harness.withdrawn.count == 1)
    }

    @Test func aPartialSpeechFailureKeepsTheHeardTurnAndDoesNotRepeatItOnHandBack() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        harness.speeches[0].onAudio(Data([1, 2]))
        harness.finishSpeech(0, .failure(DoubaoVoiceServices.ServiceError(message: "stream lost")))
        await harness.until { if case .failed = agent.phase { true } else { false } }
        #expect(harness.withdrawn.isEmpty)
        #expect(agent.historyForTesting.last?.content == "Friday works.")
        agent.handBack()
        await harness.drain()
        #expect(agent.phase == .listening)
        #expect(harness.chats.count == 1)
    }

    @Test func remoteSpeechInterruptsPlaybackEvenAfterSynthesisFinishedStreaming() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0)
        await harness.until { harness.speeches.count == 1 }
        harness.speeches[0].onAudio(Data([1, 2]))
        harness.finishSpeech(0)
        await harness.until { agent.phase == .listening }
        agent.noteRemoteSpeechStarted()
        #expect(harness.interruptions == 1)
        #expect(agent.phase == .listening)
        agent.takeOver()
        let before = harness.interruptions
        agent.noteRemoteSpeechStarted()
        #expect(harness.interruptions == before)
        #expect(agent.phase == .handedOver)
    }

    @Test func anEmptyProposedTurnFailsAndRemainsRetryable() async throws {
        let harness = CallAgentServiceHarness()
        let agent = harness.agent()
        defer { agent.end(); harness.cleanUp() }
        agent.replyDelay = .zero
        agent.begin(config())
        agent.noteRemote("Friday?")
        await harness.until { harness.chats.count == 1 }
        harness.finishChat(0, .success(#"{"say":"  ","gloss":"","hang_up":false}"#))
        await harness.drain()
        #expect({ if case .failed = agent.phase { true } else { false } }())
        #expect(harness.speeches.isEmpty)
        #expect(agent.historyForTesting.map(\.content) == ["Friday?"])
        agent.handBack()
        await harness.drain()
        #expect(harness.chats.count == 2)
    }
}

/// Each test supplies its response through its own session, so parallel tests
/// cannot consume one another's fixtures or reach the network.
private final class SpeechResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let status = Int(request.value(forHTTPHeaderField: "X-Test-Status") ?? "200") ?? 200
        let body = Data(base64Encoded: request.value(forHTTPHeaderField: "X-Test-Body") ?? "") ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct DoubaoVoiceHTTPTests {
    private let credentials = CredentialStore.DoubaoCredentials(appID: "test-app", accessToken: "test-token")

    private func session(_ body: String, status: Int = 200) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpeechResponseProtocol.self]
        config.httpAdditionalHeaders = [
            "X-Test-Body": Data(body.utf8).base64EncodedString(),
            "X-Test-Status": String(status),
        ]
        return URLSession(configuration: config)
    }

    @Test(arguments: [
        "", "not JSON", #"{"code":0,"data":"%%%"}"#,
        #"{"data":"AQIDBA=="}"#,
        #"{"code":0,"data":"AQIDBA=="}"#,
        #"{"code":20000000}"#,
    ])
    func incompleteOrMalformedSynthesisFails(_ body: String) async {
        let session = session(body)
        defer { session.invalidateAndCancel() }
        await #expect(throws: DoubaoVoiceServices.ServiceError.self) {
            try await DoubaoVoiceServices.synthesize(
                text: "Hello", speaker: "test-speaker", language: "en",
                credentials: credentials, session: session
            ) { _ in }
        }
    }

    @Test func completedSynthesisDeliversPCM() async throws {
        let session = session("{\"code\":0,\"data\":\"AQIDBA==\"}\n{\"code\":20000000}\n")
        defer { session.invalidateAndCancel() }
        let received = OSAllocatedUnfairLock(initialState: Data())
        try await DoubaoVoiceServices.synthesize(
            text: "Hello", speaker: "test-speaker", language: "en",
            credentials: credentials, session: session
        ) { chunk in received.withLock { $0.append(chunk) } }
        #expect(received.withLock { $0 } == Data([1, 2, 3, 4]))
    }

    @Test func completionCanCarryTheFinalPCM() async throws {
        let session = session(#"{"code":20000000,"data":"AQIDBA=="}"#)
        defer { session.invalidateAndCancel() }
        let received = OSAllocatedUnfairLock(initialState: Data())
        try await DoubaoVoiceServices.synthesize(
            text: "Hello", speaker: "test-speaker", language: "en",
            credentials: credentials, session: session
        ) { chunk in received.withLock { $0.append(chunk) } }
        #expect(received.withLock { $0 } == Data([1, 2, 3, 4]))
    }

    @Test func httpSynthesisFailureIsReported() async {
        let session = session("upstream unavailable", status: 503)
        defer { session.invalidateAndCancel() }
        await #expect(throws: DoubaoVoiceServices.ServiceError.self) {
            try await DoubaoVoiceServices.synthesize(
                text: "Hello", speaker: "test-speaker", language: "en",
                credentials: credentials, session: session
            ) { _ in }
        }
    }

    @Test(arguments: ["", "not JSON", "{}", #"{"BaseResp":{}}"#])
    func malformedEnrollmentResponseFails(_ body: String) async {
        let session = session(body)
        defer { session.invalidateAndCancel() }
        await #expect(throws: DoubaoVoiceServices.ServiceError.self) {
            try await DoubaoVoiceServices.uploadSample(
                Data([1, 2]), format: "wav", speakerID: "S_test",
                credentials: credentials, session: session
            )
        }
    }

    @Test func validEnrollmentResponseSucceeds() async throws {
        let session = session(#"{"BaseResp":{"StatusCode":0}}"#)
        defer { session.invalidateAndCancel() }
        try await DoubaoVoiceServices.uploadSample(
            Data([1, 2]), format: "wav", speakerID: "S_test",
            credentials: credentials, session: session
        )
    }
}

struct AgentChatHTTPTests {
    private let credentials = CredentialStore.AgentCredentials(apiKey: "test-key", model: "test-model")

    private func session(_ body: String, status: Int = 200) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpeechResponseProtocol.self]
        config.httpAdditionalHeaders = [
            "X-Test-Body": Data(body.utf8).base64EncodedString(),
            "X-Test-Status": String(status),
        ]
        return URLSession(configuration: config)
    }

    @Test func aChatResponsePassesThroughTheProductionHTTPClient() async throws {
        let session = session(#"{"choices":[{"message":{"content":"Hello"}}]}"#)
        defer { session.invalidateAndCancel() }
        let reply = try await ChatCompletionClient.complete(
            [.init(role: .user, content: "Hi")], credentials: credentials, session: session
        )
        #expect(reply == "Hello")
    }

    @Test(arguments: [
        "not JSON", #"{"choices":[]}"#, #"{"error":{"message":"quota"}}"#,
        #"{"choices":[{"message":{"content":"   "}}]}"#,
    ])
    func malformedOrEmptyChatCannotBeMistakenForASpokenReply(_ body: String) async {
        let session = session(body)
        defer { session.invalidateAndCancel() }
        await #expect(throws: ChatCompletionClient.ServiceError.self) {
            try await ChatCompletionClient.complete(
                [.init(role: .user, content: "Hi")], credentials: credentials, session: session
            )
        }
    }

    @Test func aNonSuccessHTTPChatResponseIsReported() async {
        let session = session("unavailable", status: 503)
        defer { session.invalidateAndCancel() }
        await #expect(throws: ChatCompletionClient.ServiceError.self) {
            try await ChatCompletionClient.complete(
                [.init(role: .user, content: "Hi")], credentials: credentials, session: session
            )
        }
    }
}

struct AgentServiceParsingTests {
    @Test func sessionsSavedBeforeTheAgentStillLoad() throws {
        let old = #"{"direction":"local","startedAt":0,"transcript":"你好","translation":"Hello"}"#
        let turn = try JSONDecoder().decode(SessionRecord.Turn.self, from: Data(old.utf8))
        #expect(turn.isAgent == false)
        var agentTurn = turn
        agentTurn.isAgent = true
        let round = try JSONDecoder().decode(
            SessionRecord.Turn.self, from: JSONEncoder().encode(agentTurn))
        #expect(round.isAgent)
    }


    @Test func chatReplyContentIsExtracted() throws {
        let body = #"{"choices":[{"message":{"role":"assistant","content":"{\"say\":\"Hi\"}"}}]}"#
        #expect(try ChatCompletionClient.parseReply(Data(body.utf8)) == #"{"say":"Hi"}"#)
    }

    @Test func chatErrorsAreReported() {
        let body = #"{"error":{"message":"bad key"}}"#
        #expect(throws: ChatCompletionClient.ServiceError(message: "bad key")) {
            try ChatCompletionClient.parseReply(Data(body.utf8))
        }
    }

    @Test func synthesisLinesDecodeAudioEndAndErrors() {
        let audio = Data([1, 2, 3, 4])
        #expect(DoubaoVoiceServices.parseSynthesisLine(
            #"{"code":0,"data":"\#(audio.base64EncodedString())"}"#) == .audio(audio))
        #expect(DoubaoVoiceServices.parseSynthesisLine(#"{"code":20000000,"data":null}"#) == .done)
        #expect(DoubaoVoiceServices.parseSynthesisLine(#"{"code":45000000,"message":"quota"}"#)
                == .failed("45000000: quota"))
        #expect(DoubaoVoiceServices.parseSynthesisLine("") == .ignored)
    }

    @Test func clonedVoicesNameTheirModel() {
        let cloned = DoubaoVoiceServices.synthesisBody(text: "Hi", speaker: "S_1", language: nil)
        let preset = DoubaoVoiceServices.synthesisBody(text: "Hi", speaker: "zh_female_x", language: nil)
        #expect((cloned["req_params"] as? [String: Any])?["model"] as? String
                == DoubaoVoiceServices.cloneModel)
        #expect((preset["req_params"] as? [String: Any])?["model"] == nil)
    }

    @Test func sampleTranscriptIsSentOnlyWhenGiven() {
        func sample(_ transcript: String) -> [String: Any]? {
            let body = DoubaoVoiceServices.uploadBody(Data([1]), format: "wav", speakerID: "S_1",
                                                     transcript: transcript, appID: "a")
            return (body["audios"] as? [[String: Any]])?.first
        }
        let english = DoubaoVoiceServices.uploadBody(Data([1]), format: "wav", speakerID: "S_1",
                                                    transcript: "", language: "en", appID: "a")
        #expect(english["language"] as? Int == 1)
        #expect(DoubaoVoiceServices.uploadBody(Data([1]), format: "wav", speakerID: "S_1",
                                               transcript: "", appID: "a")["language"] == nil)
        #expect(sample("  ")?["text"] == nil)
        #expect(sample("你好，今天天气不错")?["text"] as? String == "你好，今天天气不错")
    }

    @Test func synthesisAsksForPlayerReadyPCM() {
        let body = DoubaoVoiceServices.synthesisBody(text: "Hi", speaker: "S_1", language: "en")
        let params = body["req_params"] as? [String: Any]
        let audio = params?["audio_params"] as? [String: Any]
        #expect(params?["speaker"] as? String == "S_1")
        #expect(audio?["format"] as? String == "pcm")
        #expect(audio?["sample_rate"] as? Int == 24_000)
        #expect((params?["additions"] as? String)?.contains("\"explicit_language\":\"en\"") == true)
    }
}
