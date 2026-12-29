import Foundation
import Network
import Testing
@testable import Verelay

struct OpenAITranslationTests {
    private func config(
        target: String? = "zh", baseURL: String = "", key: String = "test-key"
    ) -> OpenAITranslationClient.Config {
        .init(apiKey: key, baseURL: baseURL, sourceLanguage: "en", targetLanguage: target, wantsAudio: true)
    }

    @Test func addressComesFromTheBaseURL() {
        #expect(config().url?.absoluteString
                == "wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate")
        #expect(config(baseURL: " http://localhost:8080/v1/ ").url?.absoluteString
                == "ws://localhost:8080/v1/realtime/translations?model=gpt-realtime-translate")
        #expect(config(baseURL: "not a url").url == nil)
    }

    @Test func preflightAndSocketUseTheSameGatewayValidation() {
        func error(_ address: String, key: String = "test") -> String? {
            CredentialStore.ForProvider.openai(.init(apiKey: key, baseURL: address)).validationErrorKey
        }
        for address in ["not a url", "https:///v1", "ftp://host", "https://%20", "ws://host:0",
                        "https://host:65536", "ws://host:98765432109876543210", "https://host/v1#fragment"] {
            #expect(error(address) == "error.invalidOpenAIBaseURL")
            #expect(config(baseURL: address).url == nil)
        }
        for address in ["", "  ", "HTTP://localhost:8080/v1", "wss://example.com/v1/", "ws://[::1]:8080/v1"] {
            #expect(error(address) == nil)
            #expect(config(baseURL: address).url != nil)
        }
        #expect(error("bad", key: "  ") == TranslationProvider.openai.missingCredentialsKey)
    }

    @Test func upsamplingIsContinuousAcrossChunks() {
        // A ramp: any seam between chunks would show as a step.
        let ramp = (0..<1_600).map { Int16($0 * 10) }
        let pcm = ramp.withUnsafeBytes { Data($0) }
        var whole = PCMUpsampler(), split = PCMUpsampler()
        let expected = whole.process(pcm)
        var actual = Data()
        // Odd sizes, so samples straddle chunks too.
        for start in stride(from: 0, to: pcm.count, by: 333) {
            actual += split.process(pcm.subdata(in: start..<min(start + 333, pcm.count)))
        }
        #expect(actual == expected)
        #expect(abs(expected.count - pcm.count * 3 / 2) <= 4)
        let samples = expected.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        #expect(zip(samples, samples.dropFirst()).allSatisfy { (6...7).contains($1 - $0) })
    }

    /// The documented exchange, over a real socket.
    @Test func aSessionProducesAlignedCardsAudioAndACleanFinish() async throws {
        let speech = Data((0..<6_000).flatMap { _ in [UInt8(0x10), UInt8(0x27)] })
        let received = LockedBox<[String]>([])
        let server = try await LoopbackWebSocketServer { _, connection in
            @Sendable func send(_ json: [String: Any]) {
                LoopbackWebSocketServer.send(connection, json: json, binary: false)
            }
            send(["type": "session.created"])
            LoopbackWebSocketServer.receiveText(connection) { text in
                if text.contains("session.update") {
                    received.withLock { $0.append(text) }
                    send(["type": "session.updated"])
                } else if text.contains("session.close") {
                    send(["type": "session.output_transcript.delta", "delta": "所以周二发货。"])
                    send(["type": "session.closed"])
                } else if text.contains("input_audio_buffer.append"), received.current.count == 1 {
                    received.withLock { $0.append("audio") }
                    send(["type": "session.input_transcript.delta", "delta": "Our warehouse is closed on Monday. So we"])
                    send(["type": "session.output_transcript.delta", "delta": "我们的仓库周一不开门。"])
                    send(["type": "session.output_audio.delta", "delta": speech.base64EncodedString()])
                    send(["type": "session.input_transcript.delta", "delta": " ship on Tuesday."])
                }
            }
        }
        defer { server.stop() }

        let events = LockedBox<[TranslationEvent]>([])
        let client = OpenAITranslationClient(
            config: config(baseURL: "http://127.0.0.1:\(server.port)/v1"), diagnosticLabel: "test-openai"
        )
        defer { client.close() }
        client.onEvent = { event in events.withLock { $0.append(event) } }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(Data(count: 3_200))
        for _ in 0..<100 where !events.current.contains(where: {
            if case .transcript(let text) = $0.payload { return text.hasSuffix("Tuesday.") }
            return false
        }) { try await Task.sleep(for: .milliseconds(20)) }
        await client.finish()

        let update = try #require(received.current.first)
        #expect(update.contains("\"language\":\"zh\"") && update.contains("gpt-realtime-whisper"))
        var cards: [String] = []
        var audio = 0, finished = 0
        for event in events.current {
            switch event.payload {
            case .transcriptComplete(let text), .translationComplete(let text): cards.append(text)
            case .audio(let pcm): audio += pcm.count
            case .finished: finished += 1
            default: break
            }
        }
        #expect(cards == ["Our warehouse is closed on Monday.", "我们的仓库周一不开门。",
                          "So we ship on Tuesday.", "所以周二发货。"])
        #expect(audio == speech.count)
        #expect(finished == 1)
    }

    @Test func disconnectDuringFinishKeepsPartialTranscriptAndReportsFailure() async throws {
        let server = try await LoopbackWebSocketServer { _, connection in
            LoopbackWebSocketServer.receiveText(connection) { text in
                if text.contains("session.update") {
                    LoopbackWebSocketServer.send(connection, json: ["type": "session.updated"], binary: false)
                } else if text.contains("input_audio_buffer.append") {
                    LoopbackWebSocketServer.send(connection, json: [
                        "type": "session.input_transcript.delta", "delta": "Last utterance",
                    ], binary: false)
                } else if text.contains("session.close") {
                    connection.cancel()
                }
            }
        }
        defer { server.stop() }
        let client = OpenAITranslationClient(config: config(baseURL: "http://127.0.0.1:\(server.port)/v1"))
        defer { client.close() }
        let events = LockedBox<[TranslationEvent]>([])
        client.onEvent = { event in events.withLock { $0.append(event) } }
        client.connect()
        try #require(await client.waitUntilReady(timeout: 3))
        client.sendAudio(Data(count: 3_200))
        try #require(await waitUntil {
            events.current.contains { if case .transcript("Last utterance") = $0.payload { true } else { false } }
        })
        await client.finish()
        let terminal = events.current.compactMap { event -> String? in
            switch event.payload {
            case .transcriptComplete(let text): text
            case .responseFinished(let status): status
            case .failed: "failed"
            case .finished: "finished"
            default: nil
            }
        }
        #expect(terminal == ["Last utterance", "interrupted", "failed"])
    }

    /// The first connection dies once running; what is said meanwhile must
    /// reach the second.
    @Test func aDroppedSessionReopensAndCarriesTheAudioAcross() async throws {
        let audioOnSecond = LockedBox(0)
        let server = try await LoopbackWebSocketServer { index, connection in
            LoopbackWebSocketServer.receiveText(connection) { text in
                if text.contains("session.update") {
                    LoopbackWebSocketServer.send(connection, json: ["type": "session.updated"], binary: false)
                    if index == 0 {
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { connection.cancel() }
                    }
                } else if index == 1, text.contains("input_audio_buffer.append") {
                    audioOnSecond.withLock { $0 += 1 }
                }
            }
        }
        defer { server.stop() }
        let starts = LockedBox(0), failures = LockedBox(0)
        let client = OpenAITranslationClient(config: config(baseURL: "http://127.0.0.1:\(server.port)/v1"))
        defer { client.close() }
        client.onEvent = {
            if case .streamStarted = $0.payload { starts.withLock { $0 += 1 } }
            if case .failed = $0.payload { failures.withLock { $0 += 1 } }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        for _ in 0..<250 where !client.isFailed { try await Task.sleep(for: .milliseconds(10)) }
        client.sendAudio(Data(count: 3_200))
        for _ in 0..<250 where audioOnSecond.current == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(audioOnSecond.current == 1)
        #expect(starts.current == 2 && failures.current == 0)
    }

    @Test func anErrorBeforeTheSessionStartsIsReportedOnce() async throws {
        let server = try await LoopbackWebSocketServer { _, connection in
            LoopbackWebSocketServer.send(connection, json: [
                "type": "error", "error": ["code": "invalid_api_key", "message": "Incorrect API key"],
            ])
        }
        defer { server.stop() }
        let failures = LockedBox<[String]>([])
        let client = OpenAITranslationClient(config: config(baseURL: "http://127.0.0.1:\(server.port)/v1"))
        defer { client.close() }
        client.onEvent = { if case .failed(let text) = $0.payload { failures.withLock { $0.append(text) } } }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5) == false)
        #expect(failures.current == ["OpenAI: Incorrect API key"])
    }
}

struct ChatPlatformTests {
    @Test func platformsAreToldApartByAddress() {
        for platform in ChatPlatform.allCases { #expect(ChatPlatform(baseURL: platform.baseURL) == platform) }
        #expect(ChatPlatform(baseURL: "https://llm-1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1") == .bailian)
        #expect(ChatPlatform(baseURL: "https://notopenai.com/v1") == .custom)
    }

    @Test func switchingPlatformsKeepsEachKey() throws {
        // As saved before platforms existed.
        let old = #"{"baseURL":"https://ark.cn-beijing.volces.com/api/v3","apiKey":"ark-key","model":"ep-1"}"#
        var agent = try JSONDecoder().decode(CredentialStore.AgentCredentials.self, from: Data(old.utf8))
        agent.select(.deepseek)
        #expect(agent.apiKey.isEmpty && agent.model == "deepseek-flash")
        agent.apiKey = "ds-key"
        agent = try JSONDecoder().decode(
            CredentialStore.AgentCredentials.self, from: JSONEncoder().encode(agent))
        agent.select(.ark)
        #expect(agent.apiKey == "ark-key" && agent.model == "ep-1")
        agent.select(.deepseek)
        #expect(agent.apiKey == "ds-key")
    }

    @Test func thinkingIsTurnedOffInEachPlatformsOwnWay() {
        func body(_ platform: ChatPlatform, _ model: String = "m") -> [String: Any] {
            ChatCompletionClient.requestBody(model: model, messages: [], platform: platform)
        }
        #expect(body(.bailian)["enable_thinking"] as? Bool == false)
        #expect((body(.ark)["thinking"] as? [String: String]) == ["type": "disabled"])
        #expect(body(.openai, "gpt-6-luna")["reasoning_effort"] as? String == "none")
        #expect(body(.openai, "gpt-6.3-astra")["reasoning_effort"] as? String == "low")
        #expect(body(.openai)["temperature"] == nil && body(.openai)["max_tokens"] == nil)
        #expect(body(.custom)["thinking"] == nil)
    }

    /// Error texts as Model Studio returned them.
    @Test func aRefusedParameterIsDroppedAndTheLimitRaised() {
        var body = ChatCompletionClient.requestBody(model: "glm-5.4", messages: [], platform: .bailian)
        let thinking = "The value of the enable_thinking parameter is restricted to True."
        #expect(ChatCompletionClient.refusedParameter(in: thinking, body: body) == "enable_thinking")
        ChatCompletionClient.remove("enable_thinking", from: &body)
        #expect(body["enable_thinking"] == nil && body["max_tokens"] as? Int == 4_000)
        #expect(ChatCompletionClient.refusedParameter(in: thinking, body: body) == nil)
        #expect(ChatCompletionClient.refusedParameter(
            in: "Parameter 'temperature'=0.4 is not supported for kimi-k3 model.", body: body) == "temperature")
    }

    @Test func reasoningIsNotSpoken() {
        #expect(ChatCompletionClient.withoutReasoning("<think>hmm</think>\n你好") == "你好")
        #expect(ChatCompletionClient.withoutReasoning("你好") == "你好")
    }
}
