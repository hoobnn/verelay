import Foundation
import Testing
@testable import Verelay

struct QwenTranslationTests {
    private func client() -> QwenTranslationClient {
        QwenTranslationClient(config: .init(apiKey: "test", workspaceID: "fixture", targetLanguage: "zh"))
    }

    private struct OfflineSession: Sendable {
        struct Scheduled: Sendable {
            let delay: TimeInterval
            let fire: @Sendable () -> Void
        }
        let client = QwenTranslationClient(
            config: .init(apiKey: "test", workspaceID: "fixture", targetLanguage: "zh"),
            diagnosticLabel: "remote"
        )
        let timers = LockedBox<[Scheduled]>([])
        let sent = LockedBox<[String]>([])
        let ready = LockedBox(0)
        let failures = LockedBox<[(message: String, failed: Bool)]>([])

        init() {
            client.offlineScheduleForTesting = { [timers] delay, fire in
                timers.withLock { $0.append(Scheduled(delay: delay, fire: fire)) }
            }
            client.outboundSendForTesting = { [sent] frame, complete in
                sent.withLock { $0.append(frame) }
                complete(nil)
            }
            client.onEvent = { [weak client, ready, failures] event in
                switch event {
                case .sessionReady: ready.withLock { $0 += 1 }
                case .failed(let message):
                    failures.withLock { $0.append((message, client?.isFailed == true)) }
                default: break
                }
            }
            client.connect()
        }
    }

    @Test func activeButUnconfiguredSocketFailsWithAllUnsentAudioAccountedFor() async throws {
        let session = OfflineSession()
        let client = session.client
        defer { client.close() }
        try #require(await waitUntil { session.sent.current.count == 1 })
        #expect(session.sent.current[0].contains("session.update"))
        let timer = try #require(session.timers.current.first)
        let original = client.generationForTesting
        #expect(timer.delay == 10)
        client.receiveFrameForTesting(#"{"type":"session.created"}"#)
        for _ in 0..<25 {
            client.sendAudio(Data(repeating: 1, count: 3_200))
            client.receiveFrameForTesting(#"{"type":"rate_limits.updated"}"#)
        }
        #expect(client.bufferedBytesForTesting == 64_000)
        timer.fire()
        timer.fire()
        client.receiveFrameForTesting(#"{"type":"session.updated"}"#, generation: original)
        client.sendAudio(Data("late".utf8))
        let failure = try #require(session.failures.current.first)
        #expect(failure.failed && failure.message.contains("remote"))
        #expect(failure.message.contains("2500 ms") && failure.message.contains("session.updated"))
        #expect(session.failures.current.count == 1 && session.ready.current == 0)
        #expect(session.timers.current.count == 1 && session.sent.current.count == 1)
        #expect(client.isFailed && client.bufferedBytesForTesting == 0)
        #expect(await client.waitUntilReady(timeout: 0.1) == false)
    }

    @Test func acknowledgedSessionGetsBoundedRecoveryAndIgnoresOldDeadlinesAndAcks() throws {
        let session = OfflineSession()
        let client = session.client
        defer { client.close() }
        let first = try #require(session.timers.current.first)
        client.receiveFrameForTesting(#"{"type":"session.updated"}"#)
        first.fire()
        #expect(!client.isFailed && session.ready.current == 1)
        client.receiveFrameForTesting(#"{"type":"error","error":{"message":"retry me"}}"#)
        client.sendAudio(Data(repeating: 1, count: 3_200))
        for (index, delay) in [0.25, 0.5, 1.0].enumerated() {
            let old = client.generationForTesting
            try #require(session.timers.current.count == 2 + 2 * index)
            let retry = try #require(session.timers.current.last)
            #expect(retry.delay == delay)
            retry.fire()
            retry.fire()
            try #require(client.generationForTesting == old + 1)
            let deadline = try #require(session.timers.current.last)
            #expect(deadline.delay == 10)
            first.fire()
            client.receiveFrameForTesting(#"{"type":"session.updated"}"#, generation: old)
            client.receiveFrameForTesting(#"{"type":"error","error":{"message":"unauthorized"}}"#, generation: old)
            client.receiveFrameForTesting(#"{"type":"session.created"}"#)
            #expect(!client.isFailed && session.ready.current == 1 && session.failures.current.isEmpty)
            deadline.fire()
        }
        let failure = try #require(session.failures.current.first)
        #expect(failure.failed && failure.message.contains("100 ms"))
        #expect(session.timers.current.count == 7 && session.failures.current.count == 1)
        #expect(client.isFailed && client.bufferedBytesForTesting == 0)
    }

    @Test func aRejectedConfigurationIsRetiredBeforeItsFailureIsDelivered() throws {
        let session = OfflineSession()
        defer { session.client.close() }
        session.client.receiveFrameForTesting(#"{"type":"error","error":{"message":"unauthorized"}}"#)
        session.client.sendAudio(Data("late".utf8))
        session.client.receiveFrameForTesting(#"{"type":"session.updated"}"#)
        let failure = try #require(session.failures.current.first)
        #expect(failure.failed && session.client.isFailed)
        #expect(session.client.bufferedBytesForTesting == 0 && session.ready.current == 0)
    }

    @Test func captureCanQueueTheNextChunkWhileTheTransportTakesTheFirstOne() throws {
        let client = client()
        defer { client.close() }
        let submitted = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        client.outboundSendForTesting = { _, _ in
            submitted.signal()
            if resume.wait(timeout: .now() + 3) != .success { Issue.record("Transport blocked capture") }
        }
        client.installOpenSessionForTesting()
        client.sendAudio(Data("AA".utf8))
        try #require(submitted.wait(timeout: .now() + 3) == .success)
        let next = Data("BB".utf8)
        client.sendAudio(next)
        #expect(client.bufferedChunksForTesting == [next])
        resume.signal()
        #expect(client.outboundStateForTesting().pending == 1)
    }

    @Test func replacingASocketDuringEncodingReplaysTheUncommittedHeadFirst() throws {
        let client = client()
        defer { client.close() }
        let sent = LockedBox<[(frame: String, complete: @Sendable (Error?) -> Void)]>([])
        client.outboundSendForTesting = { frame, complete in sent.withLock { $0.append((frame, complete)) } }
        let prepared = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let attempts = LockedBox(0)
        client.beforeAudioCommitForTesting = {
            if attempts.withLock({ $0 += 1; return $0 == 1 }) {
                prepared.signal()
                if resume.wait(timeout: .now() + 3) != .success { Issue.record("Capture was blocked by encoding") }
            }
        }
        client.installOpenSessionForTesting()
        let chunks = ["AA", "BB", "CC"].map { Data($0.utf8) }
        client.sendAudio(chunks[0])
        try #require(prepared.wait(timeout: .now() + 3) == .success)
        client.sendAudio(chunks[1])
        client.simulateDropForTesting()
        client.sendAudio(chunks[2])
        #expect(client.bufferedChunksForTesting == chunks)
        client.installOpenSessionForTesting()
        client.receiveFrameForTesting(#"{"type":"session.updated"}"#)
        resume.signal()
        for (index, chunk) in chunks.enumerated() {
            let state = client.outboundStateForTesting()
            #expect(state.inFlight && state.pending == chunks.count - index - 1)
            try #require(sent.current.count == index + 1)
            #expect(sent.current[index].frame.contains(chunk.base64EncodedString()))
            sent.current[index].complete(nil)
        }
        #expect(!client.outboundStateForTesting().inFlight)
        #expect(attempts.current == 4 && sent.current.count == 3)
    }

    @Test func overflowWhileEncodingCannotConsumeTheReplacementHead() async throws {
        let client = client()
        defer { client.close() }
        let replacement = Data(repeating: 2, count: QwenTranslationClient.reconnectBufferBytesForTesting)
        let sent = LockedBox<[String]>([])
        let attempts = LockedBox(0)
        client.beforeAudioCommitForTesting = { [weak client] in
            if attempts.withLock({ $0 += 1; return $0 == 1 }) { client?.sendAudio(replacement) }
        }
        client.outboundSendForTesting = { frame, complete in
            sent.withLock { $0.append(frame) }
            complete(nil)
        }
        client.installOpenSessionForTesting()
        client.sendAudio(Data("old".utf8))
        try #require(await waitUntil { sent.current.count == 1 })
        #expect(sent.current[0].contains(replacement.base64EncodedString()))
        #expect(client.outboundStateForTesting().pending == 0 && attempts.current == 2)
    }

    @Test func finishFollowsEveryAcceptedChunkAndRejectsLaterCapture() async throws {
        let client = client()
        defer { client.close() }
        let sent = LockedBox<[(frame: String, complete: @Sendable (Error?) -> Void)]>([])
        client.outboundSendForTesting = { frame, complete in sent.withLock { $0.append((frame, complete)) } }
        let terminal = LockedBox<[String]>([])
        client.onEvent = { event in
            switch event {
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed: terminal.withLock { $0.append("failed") }
            default: break
            }
        }
        client.installOpenSessionForTesting()
        let stale = client.generationForTesting
        client.simulateDropForTesting()
        client.installOpenSessionForTesting()
        let chunks = ["AA", "BB"].map { Data($0.utf8) }
        for chunk in chunks { client.sendAudio(chunk) }
        let done = Task { await client.finish() }
        try #require(await waitUntil { client.outboundStateForTesting().pending == 2 })
        client.sendAudio(Data("ignored".utf8))
        client.receiveFrameForTesting(#"{"type":"session.finished"}"#, generation: stale)
        #expect(terminal.current.isEmpty)
        for (index, chunk) in chunks.enumerated() {
            try #require(sent.current.count == index + 1)
            #expect(sent.current[index].frame.contains(chunk.base64EncodedString()))
            sent.current[index].complete(nil)
            _ = client.outboundStateForTesting()
        }
        try #require(sent.current.count == 3)
        #expect(sent.current[2].frame.contains("session.finish") && terminal.current.isEmpty)
        sent.current[2].complete(nil)
        client.receiveFrameForTesting(#"{"type":"session.finished"}"#)
        await done.value
        #expect(terminal.current == ["finished"] && client.isFailed)
    }

    @Test func oldCompletionCannotAdvanceTheNewSocketOrOvertakeUnsentAudio() throws {
        let client = client()
        defer { client.close() }
        let sent = LockedBox<(audio: [String], callbacks: [@Sendable (Error?) -> Void])>(([], []))
        client.outboundSendForTesting = { frame, callback in
            let event = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
            guard let encoded = event?["audio"] as? String, let data = Data(base64Encoded: encoded) else {
                Issue.record("Expected an audio frame")
                return
            }
            sent.withLock {
                $0.audio.append(String(decoding: data, as: UTF8.self))
                $0.callbacks.append(callback)
            }
        }
        client.installOpenSessionForTesting()
        for token in ["AA", "BB", "CC"] { client.sendAudio(Data(token.utf8)) }
        try #require(client.outboundStateForTesting().pending == 2)
        client.simulateDropForTesting()
        client.sendAudio(Data("DD".utf8))
        client.installOpenSessionForTesting()
        client.onEvent = { [weak client] event in
            if case .sessionReady = event { client?.sendAudio(Data("EE".utf8)) }
        }
        client.receiveFrameForTesting(#"{"type":"session.updated","session":{}}"#)
        try #require(client.outboundStateForTesting().pending == 3)
        try #require(sent.current.audio == ["AA", "BB"])
        sent.current.callbacks[0](URLError(.cancelled))
        #expect(client.outboundStateForTesting().pending == 3)
        #expect(sent.current.audio == ["AA", "BB"])
        client.simulateDropForTesting()
        client.sendAudio(Data("FF".utf8))
        client.installOpenSessionForTesting()
        client.onEvent = { [weak client] event in
            if case .sessionReady = event { client?.sendAudio(Data("GG".utf8)) }
        }
        client.receiveFrameForTesting(#"{"type":"session.updated","session":{}}"#)
        try #require(client.outboundStateForTesting().pending == 4)
        sent.current.callbacks[1](nil)
        #expect(client.outboundStateForTesting().pending == 4)
        for index in 2...6 {
            try #require(sent.current.callbacks.count == index + 1)
            sent.current.callbacks[index](nil)
            _ = client.outboundStateForTesting()
        }
        #expect(sent.current.audio == ["AA", "BB", "CC", "DD", "EE", "FF", "GG"])
        #expect(!client.outboundStateForTesting().inFlight)
    }

    @Test func transcriptionSuppressesAllProviderOutputIncludingLinksAndFallbacks() throws {
        let config = QwenTranslationClient.Config(
            apiKey: "test", workspaceID: "fixture", targetLanguage: nil,
            wantsAudio: true, voice: .cloneOnce
        )
        #expect(config.sessionUpdate["output_modalities"] as? [String] == ["text"])
        #expect(config.sessionUpdate["enable_voice_clone"] == nil)
        let client = QwenTranslationClient(config: config)
        defer { client.close() }
        let events = LockedBox<[TranslationEvent]>([])
        client.onEvent = { event in events.withLock { $0.append(event) } }
        for frame in [
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"s","transcript":"Hello"}"#,
            #"{"type":"conversation.item.created","item":{"id":"t"},"previous_item_id":"s"}"#,
            #"{"type":"response.created","response":{"id":"r"}}"#,
            #"{"type":"response.output_item.added","response_id":"r","item":{"id":"t"}}"#,
            #"{"type":"response.text.delta","item_id":"t","delta":"你"}"#,
            #"{"type":"response.text.done","item_id":"t","text":"你好"}"#,
            #"{"type":"response.audio.delta","item_id":"t","delta":"AQI="}"#,
            #"{"type":"response.audio.done","item_id":"t"}"#,
            #"{"type":"response.done","response":{"id":"r","status":"completed","output":[{"id":"t","content":[{"text":"你好"}]}]}}"#,
        ] { client.receiveFrameForTesting(frame) }
        try #require(events.current.count == 1)
        guard case .identified(let id, .transcriptComplete("Hello")) = events.current[0] else {
            Issue.record("Only source ASR should reach the board")
            return
        }
        #expect(id.itemID == "s")
    }

    @Test func finishSendFailureIsVisibleAndDoesNotSignalSuccess() async {
        let client = client()
        let terminal = LockedBox<[String]>([])
        client.onEvent = { event in
            switch event.payload {
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed: terminal.withLock { $0.append("failed") }
            default: break
            }
        }
        client.installOpenSessionForTesting()
        client.outboundSendForTesting = { _, completion in completion(URLError(.networkConnectionLost)) }
        await client.finish()
        client.receiveFrameForTesting(#"{"type":"session.finished"}"#)
        #expect(terminal.current == ["failed"])
    }
}
