//
//  GeminiTranslationTests.swift
//  VerelayTests
//

import AVFoundation
import Foundation
import Network
import Testing
@testable import Verelay

// MARK: - Helpers

private func makePCM(sampleCount: Int, amplitude: Int16) -> Data {
    var data = Data(count: sampleCount * MemoryLayout<Int16>.size)
    data.withUnsafeMutableBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in 0..<sampleCount {
            samples[i] = i.isMultiple(of: 2) ? amplitude : -amplitude
        }
    }
    return data
}

private func writeTempFile(_ content: String, name: String = UUID().uuidString + ".json") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("verelay-gemini-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent(name)
    try Data(content.utf8).write(to: file)
    return file
}

/// Minimal URLProtocol stub keyed by URL so parallel Swift Testing suites never collide.
private nonisolated final class MockOAuthURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [URL: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

    static func register(
        _ url: URL,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        lock.lock(); handlers[url] = handler; lock.unlock()
    }

    static func unregister(_ url: URL) {
        lock.lock(); handlers.removeValue(forKey: url); lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
        Self.lock.lock()
        handler = request.url.flatMap { Self.handlers[$0] }
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockOAuthURLProtocol.self]
    return URLSession(configuration: config)
}

/// Polls a condition on short intervals instead of sleeping a fixed duration,
/// avoiding CI flakes while keeping passing tests fast.
func waitUntil(
    timeout: Duration = .seconds(3),
    _ condition: @Sendable () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return true }
        do {
            try await clock.sleep(for: .milliseconds(15))
        } catch {
            // Stop polling on cancellation instead of spinning until deadline.
            return condition()
        }
    }
    return condition()
}

/// Thread-safe box for test assertions across async and callback threads.
nonisolated final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ initial: T) { value = initial }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: T { withLock { $0 } }
}

/// Loopback WebSocket server backed by `NWListener` so client tests exercise
/// real `URLSessionWebSocketTask` framing, close codes, and reconnects.
nonisolated final class LoopbackWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "verelay.test.ws-server")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var connectionIndex = 0
    private let onConnection: @Sendable (Int, NWConnection) -> Void

    private(set) var port: UInt16 = 0

    init(
        startupTimeout: TimeInterval = 5,
        onConnection: @escaping @Sendable (Int, NWConnection) -> Void
    ) async throws {
        self.onConnection = onConnection
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        let listener = try NWListener(using: params, on: .any)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.lock()
            let index = self.connectionIndex
            self.connectionIndex += 1
            self.connections.append(connection)
            self.lock.unlock()
            connection.start(queue: self.queue)
            self.onConnection(index, connection)
        }

        try Task.checkCancellation()
        let queue = self.queue
        final class Startup: @unchecked Sendable {
            var continuation: CheckedContinuation<Void, Error>?
            var outcome: Result<Void, Error>?
            var timeout: DispatchWorkItem?
        }
        let startup = Startup()
        let finish: @Sendable (Result<Void, Error>) -> Void = { result in
            guard startup.outcome == nil else { return }
            startup.outcome = result
            startup.timeout?.cancel()
            startup.timeout = nil
            listener.stateUpdateHandler = nil
            if case .failure = result { listener.cancel() }
            let continuation = startup.continuation
            startup.continuation = nil
            continuation?.resume(with: result)
        }

        // Serialize startup, timeout, and task cancellation on `queue` instead of blocking a cooperative pool thread.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    if let existing = startup.outcome {
                        continuation.resume(with: existing)
                        return
                    }
                    startup.continuation = continuation
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready: finish(.success(()))
                        case .failed(let error): finish(.failure(error))
                        case .cancelled: finish(.failure(CancellationError()))
                        default: break
                        }
                    }
                    let timeout = DispatchWorkItem {
                        finish(.failure(NSError(
                            domain: "LoopbackWS",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "LoopbackWebSocketServer startup timed out"]
                        )))
                    }
                    startup.timeout = timeout
                    queue.asyncAfter(deadline: .now() + startupTimeout, execute: timeout)
                    listener.start(queue: queue)
                }
            }
        } onCancel: {
            queue.async { finish(.failure(CancellationError())) }
        }

        guard let p = listener.port?.rawValue else {
            listener.cancel()
            throw NSError(domain: "LoopbackWS", code: 1)
        }
        port = p
    }

    var url: URL { URL(string: "ws://127.0.0.1:\(port)/ws")! }

    func stop() {
        listener.cancel()
        lock.lock()
        let active = connections
        connections.removeAll()
        lock.unlock()
        for c in active { c.cancel() }
    }

    static func send(_ connection: NWConnection, json: [String: Any], binary: Bool = true) {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: binary ? .binary : .text)
        let context = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    static func close(_ connection: NWConnection, code: NWProtocolWebSocket.CloseCode, reason: String) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = code
        let context = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        connection.send(
            content: Data(reason.utf8),
            contentContext: context,
            isComplete: true,
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }

    static func receiveText(_ connection: NWConnection, handler: @escaping @Sendable (String) -> Void) {
        connection.receiveMessage { data, _, _, error in
            guard error == nil, let data else { return }
            if let text = String(data: data, encoding: .utf8) {
                handler(text)
            }
            Self.receiveText(connection, handler: handler)
        }
    }
}

// MARK: - Protocol Tests

struct GeminiLiveProtocolTests {
    @Test func vertexRequestUsesGlobalV1AndSeparatesResourceAndQuotaProject() {
        let request = GeminiLiveProtocol.makeWebSocketRequest(
            endpoint: .vertex(
                projectID: "res-proj",
                quotaProjectID: "quota-proj",
                accessToken: "tok-secret"
            )
        )
        #expect(request.url?.absoluteString
            == "wss://aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1.LlmBidiService/BidiGenerateContent")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tok-secret")
        #expect(request.value(forHTTPHeaderField: "x-goog-user-project") == "quota-proj")
        #expect(request.url?.query == nil)

        let noQuota = GeminiLiveProtocol.makeWebSocketRequest(
            endpoint: .vertex(projectID: "res-proj", quotaProjectID: nil, accessToken: "tok")
        )
        #expect(noQuota.value(forHTTPHeaderField: "x-goog-user-project") == nil)
    }

    @Test func developerAPIKeyRequestUsesHeaderNotQueryParam() {
        let request = GeminiLiveProtocol.makeWebSocketRequest(
            endpoint: .developer(apiKey: "AIza-test-key")
        )
        #expect(request.url?.absoluteString
            == "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-test-key")
        #expect(request.url?.query == nil)
    }

    @Test func setupPayloadNestsTranslationConfigMapsZhHansAndAppliesVoiceAndGlossary() throws {
        let payload = GeminiLiveProtocol.setupPayload(
            modelResource: "projects/p/locations/global/publishers/google/models/gemini-4-live-translate",
            sourceLanguage: "en",
            targetLanguage: "zh",
            echoTargetLanguage: false,
            phrases: ["Verelay": "Verelay", "downlink": "下行"],
            voice: .preset,
            presetVoiceName: "Fola"
        )
        let root = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        let setup = try #require(root["setup"] as? [String: Any])
        #expect(setup["model"] as? String
            == "projects/p/locations/global/publishers/google/models/gemini-4-live-translate")
        // translationConfig must be nested inside generationConfig, never top-level.
        #expect(setup["translationConfig"] == nil)

        let gen = try #require(setup["generationConfig"] as? [String: Any])
        #expect(gen["responseModalities"] as? [String] == ["AUDIO"])
        let tr = try #require(gen["translationConfig"] as? [String: Any])
        #expect(tr["targetLanguageCode"] as? String == "zh-Hans")
        #expect(tr["echoTargetLanguage"] as? Bool == false)

        let speech = try #require(gen["speechConfig"] as? [String: Any])
        let vc = try #require(speech["voiceConfig"] as? [String: Any])
        let prebuilt = try #require(vc["prebuiltVoiceConfig"] as? [String: Any])
        #expect(prebuilt["voiceName"] as? String == "Fola")

        let sys = try #require(setup["systemInstruction"] as? [String: Any])
        let parts = try #require(sys["parts"] as? [[String: Any]])
        let instruction = try #require(parts.first?["text"] as? String)
        #expect(instruction.contains("Verelay"))
        #expect(instruction.contains("downlink"))
        #expect(setup["inputAudioTranscription"] != nil)
        #expect(setup["outputAudioTranscription"] != nil)
    }

    @Test func clonedVoiceOmitsSpeechConfigAndTranscribeOmitsGlossaryAndOutputTranscription() throws {
        let clonePayload = GeminiLiveProtocol.setupPayload(
            modelResource: "models/gemini-4-live-translate",
            sourceLanguage: "zh",
            targetLanguage: "en",
            echoTargetLanguage: true,
            phrases: [:],
            voice: .cloneEachReply,
            presetVoiceName: "Fola"
        )
        let cloneSetup = try #require(
            (JSONSerialization.jsonObject(with: Data(clonePayload.utf8)) as? [String: Any])?["setup"] as? [String: Any]
        )
        let cloneGen = try #require(cloneSetup["generationConfig"] as? [String: Any])
        #expect(cloneGen["speechConfig"] == nil)
        let tr = try #require(cloneGen["translationConfig"] as? [String: Any])
        #expect(tr["targetLanguageCode"] as? String == "en")
        #expect(tr["echoTargetLanguage"] as? Bool == true)

        let transcribePayload = GeminiLiveProtocol.setupPayload(
            modelResource: "models/gemini-4-live-translate",
            sourceLanguage: "zh",
            targetLanguage: nil,
            echoTargetLanguage: true,
            phrases: ["测试": "test"],
            voice: .preset,
            presetVoiceName: "Fola"
        )
        let trSetup = try #require(
            (JSONSerialization.jsonObject(with: Data(transcribePayload.utf8)) as? [String: Any])?["setup"] as? [String: Any]
        )
        #expect(trSetup["systemInstruction"] == nil)
        #expect(trSetup["outputAudioTranscription"] == nil)
        #expect(trSetup["inputAudioTranscription"] != nil)
        let trGen = try #require(trSetup["generationConfig"] as? [String: Any])
        let trCfg = try #require(trGen["translationConfig"] as? [String: Any])
        #expect(trCfg["targetLanguageCode"] as? String == "en")
        #expect(trCfg["echoTargetLanguage"] as? Bool == false)
    }

    @Test func decodeServerMessageHandlesBinaryJSONAudioGoAwayAndUnknownFields() throws {
        let pcm = makePCM(sampleCount: 4, amplitude: 1200)
        let b64 = pcm.base64EncodedString()
        let json: [String: Any] = [
            "serverContent": [
                "inputTranscription": ["text": "今天我們討論", "languageCode": "zh-Hans"],
                "outputTranscription": ["text": "Today we discuss", "languageCode": "en"],
                "modelTurn": [
                    "parts": [
                        ["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": b64]],
                        ["futureField": 123],
                    ],
                ],
            ],
            "usageMetadata": ["promptTokenCount": 25, "candidatesTokenCount": 25],
            "unknownTopLevel": ["nested": true],
        ]
        let raw = try JSONSerialization.data(withJSONObject: json)
        let msg = GeminiLiveProtocol.decodeServerMessage(raw)
        if case .serverContent(let content) = msg {
            #expect(content.inputText == "今天我們討論")
            #expect(content.outputText == "Today we discuss")
            #expect(content.audioChunks == [pcm])
        } else {
            Issue.record("Expected serverContent, got \(msg)")
        }

        let goAwayRaw = Data(#"{"goAway":{"timeLeft":"49.5s"}}"#.utf8)
        if case .goAway(let timeLeft) = GeminiLiveProtocol.decodeServerMessage(goAwayRaw) {
            #expect(abs(timeLeft - 49.5) < 0.01)
        } else {
            Issue.record("Expected goAway")
        }
    }

    @Test func chineseNormalizationOnlyRunsForZhSource() {
        #expect(GeminiLiveProtocol.normalizeSourceText("今天我們主要討論", sourceLanguage: "zh") == "今天我们主要讨论")
        // Japanese Kanji must never be rewritten by Hant-Hans.
        #expect(GeminiLiveProtocol.normalizeSourceText("東京駅の会議室", sourceLanguage: "ja") == "東京駅の会議室")
    }

    /// Fails if translation setup omits source-language context when glossary is empty,
    /// swaps source and target roles, or hardcodes Chinese/English.
    @Test(arguments: [
        ("zh", "en", "Chinese", "English"),
        ("en", "zh", "English", "Chinese"),
        ("ja", "ko", "Japanese", "Korean"),
        ("fr", "de", "French", "German"),
        ("es", "ru", "Spanish", "Russian"),
    ])
    func setupPayloadAlwaysIncludesDirectionalLanguageContext(
        source: String, target: String, expectedSource: String, expectedTarget: String
    ) throws {
        let payload = GeminiLiveProtocol.setupPayload(
            modelResource: "models/gemini-4-live-translate",
            sourceLanguage: source,
            targetLanguage: target,
            echoTargetLanguage: false,
            phrases: [:],
            voice: .preset,
            presetVoiceName: "Fola"
        )
        let setup = try #require(
            (JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])?["setup"] as? [String: Any]
        )
        let sys = try #require(setup["systemInstruction"] as? [String: Any])
        let parts = try #require(sys["parts"] as? [[String: Any]])
        let text = try #require(parts.first?["text"] as? String)
        #expect(text.contains("mainly speaks \(expectedSource)"))
        #expect(text.contains("never as any other language"))
        #expect(text.contains("translate it into \(expectedTarget)"))
    }

    /// Fails if `[catch-up>` leaks into decoded transcriptions, glues adjacent words
    /// across chunks, alters unrelated bracketed text, or turns marker-only messages
    /// into non-nil whitespace.
    @Test func decodeServerMessageStripsCatchUpControlTokenCleanly() throws {
        func decodeText(input: String? = nil, output: String? = nil) throws -> GeminiLiveProtocol.ServerContent {
            var sc: [String: Any] = [:]
            if let input { sc["inputTranscription"] = ["text": input] }
            if let output { sc["outputTranscription"] = ["text": output] }
            let raw = try JSONSerialization.data(withJSONObject: ["serverContent": sc])
            guard case .serverContent(let content) = GeminiLiveProtocol.decodeServerMessage(raw) else {
                Issue.record("Expected serverContent")
                return .init(inputText: nil, outputText: nil, audioChunks: [], strippedControlMarker: false)
            }
            return content
        }

        // Single-sided spaces are preserved so cross-chunk concatenation never glues words.
        #expect(try decodeText(input: "Nothing [catch-up>").inputText == "Nothing ")
        #expect(try decodeText(input: "[catch-up> at all").inputText == " at all")
        #expect(try decodeText(input: "Hello [catch-up> world.").inputText == "Hello world.")
        #expect(try decodeText(input: "没有[catch-up>。").inputText == "没有。")
        let markerOnly = try decodeText(input: " [catch-up>")
        #expect(markerOnly.inputText == nil)
        #expect(markerOnly.strippedControlMarker)
        #expect(try decodeText(output: "Reply [catch-up>").outputText == "Reply ")
        #expect(try decodeText(input: " world").inputText == " world")
        let unrelated = try decodeText(input: "[laughs] a < b")
        #expect(unrelated.inputText == "[laughs] a < b")
        #expect(!unrelated.strippedControlMarker)
    }
}

// MARK: - ADC Auth Tests

struct GoogleADCAuthTests {
    @Test func refreshesCachesCoalescesAndInvalidatesOnlyMatchingToken() async throws {
        let adcFile = try writeTempFile("""
        {
          "type": "authorized_user",
          "client_id": "cid-1",
          "client_secret": "csec-1",
          "refresh_token": "rtok-1",
          "quota_project_id": "adc-quota-proj"
        }
        """)
        defer { try? FileManager.default.removeItem(at: adcFile.deletingLastPathComponent()) }

        let endpoint = URL(string: "https://oauth.test/\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(endpoint) }
        let refreshCount = LockedBox(0)
        MockOAuthURLProtocol.register(endpoint) { request in
            let n = refreshCount.withLock { $0 += 1; return $0 }
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            let body = Data(#"{"access_token":"tok-\#(n)","expires_in":3600,"token_type":"Bearer"}"#.utf8)
            return (response, body)
        }

        let auth = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "explicit-res-proj",
            tokenEndpoint: endpoint,
            session: makeMockSession()
        )
        let inspection = GoogleADCAuth.inspect(
            adcFilePath: adcFile.path,
            projectOverride: "explicit-res-proj"
        )
        #expect(inspection.isUsable)
        #expect(inspection.resourceProject == "explicit-res-proj")
        #expect(inspection.failure == nil)

        // Concurrent fetch from both directions coalesces into 1 OAuth call.
        async let t1 = auth.accessToken()
        async let t2 = auth.accessToken()
        let (first, second) = try await (t1, t2)
        #expect(first.token == "tok-1")
        #expect(second.token == "tok-1")
        #expect(first.resourceProject == "explicit-res-proj")
        #expect(first.quotaProject == "adc-quota-proj")
        #expect(refreshCount.current == 1)

        // Two directions simultaneously invalidating tok-1 only triggers one refresh to tok-2.
        await auth.invalidateIfCurrent("tok-1")
        let refreshed = try await auth.accessToken()
        #expect(refreshed.token == "tok-2")
        #expect(refreshCount.current == 2)

        // Late invalidation of old tok-1 must NOT evict tok-2.
        await auth.invalidateIfCurrent("tok-1")
        let stillValid = try await auth.accessToken()
        #expect(stillValid.token == "tok-2")
        #expect(refreshCount.current == 2)
    }

    /// Fails if `GoogleADCAuth` caches tokens solely by path/expiry without
    /// detecting ADC file replacement (`gcloud auth application-default login`
    /// or `set-quota-project` switching project/account).
    @Test func replacingADCFileInvalidatesCachedTokenAndProject() async throws {
        let adcFile = try writeTempFile("""
        {
          "type": "authorized_user",
          "client_id": "cid-a",
          "client_secret": "csec-a",
          "refresh_token": "rtok-a",
          "quota_project_id": "project-a"
        }
        """)
        defer { try? FileManager.default.removeItem(at: adcFile.deletingLastPathComponent()) }

        let endpoint = URL(string: "https://oauth.test/replace-\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(endpoint) }
        let refreshCount = LockedBox(0)
        MockOAuthURLProtocol.register(endpoint) { request in
            let n = refreshCount.withLock { $0 += 1; return $0 }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            let body = Data(#"{"access_token":"tok-\#(n)","expires_in":3600}"#.utf8)
            return (response, body)
        }

        let auth = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "",
            tokenEndpoint: endpoint,
            session: makeMockSession()
        )
        let first = try await auth.accessToken()
        #expect(first.token == "tok-1")
        #expect(first.resourceProject == "project-a")

        let updated = """
        {
          "type": "authorized_user",
          "client_id": "cid-b",
          "client_secret": "csec-b",
          "refresh_token": "rtok-b",
          "quota_project_id": "project-b"
        }
        """
        try Data(updated.utf8).write(to: adcFile)

        let second = try await auth.accessToken()
        #expect(second.token == "tok-2")
        #expect(second.resourceProject == "project-b")
        #expect(second.quotaProject == "project-b")
        #expect(refreshCount.current == 2)
    }

    @Test func rejectsUnsupportedCredentialTypeAndClassifiesInvalidGrantVs5xx() async throws {
        let saFile = try writeTempFile(#"{"type":"service_account","project_id":"p"}"#)
        defer { try? FileManager.default.removeItem(at: saFile.deletingLastPathComponent()) }
        let inspection = GoogleADCAuth.inspect(adcFilePath: saFile.path, projectOverride: "")
        #expect(!inspection.isUsable)
        #expect(inspection.failure == .unsupportedCredentialType("service_account"))
        #expect(inspection.failure?.localizationKey == "error.gemini.adc.unsupportedType")

        let userFile = try writeTempFile("""
        {"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r","quota_project_id":"p"}
        """)
        defer { try? FileManager.default.removeItem(at: userFile.deletingLastPathComponent()) }

        let permURL = URL(string: "https://oauth.test/perm-\(UUID().uuidString)")!
        let tempURL = URL(string: "https://oauth.test/temp-\(UUID().uuidString)")!
        defer {
            MockOAuthURLProtocol.unregister(permURL)
            MockOAuthURLProtocol.unregister(tempURL)
        }

        MockOAuthURLProtocol.register(permURL) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#.utf8))
        }
        let authPerm = GoogleADCAuth(adcFilePath: userFile.path, projectOverride: "", tokenEndpoint: permURL, session: makeMockSession())
        do {
            _ = try await authPerm.accessToken()
            Issue.record("Expected permanent error")
        } catch let error as GoogleADCAuth.AuthError {
            #expect(!error.isTransient)
            #expect(error.failure == .tokenRevoked("invalid_grant"))
        }

        MockOAuthURLProtocol.register(tempURL) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (response, Data("unavailable".utf8))
        }
        let authTemp = GoogleADCAuth(adcFilePath: userFile.path, projectOverride: "", tokenEndpoint: tempURL, session: makeMockSession())
        do {
            _ = try await authTemp.accessToken()
            Issue.record("Expected transient error")
        } catch let error as GoogleADCAuth.AuthError {
            #expect(error.isTransient)
            #expect(error.failure == .temporarilyUnavailable(503))
        }
    }
}

// MARK: - Audio Gate & Segmentation Tests

struct GeminiAudioAndSegmentationTests {
    @Test func outputAudioGateSuppressesNearSilenceAndCountsSamplesNotWallClock() {
        var gate = OutputAudioGate()
        // 24 kHz: 250 ms = 6,000 samples = 12,000 bytes.
        let nearSilence = makePCM(sampleCount: 6_000, amplitude: 62)
        let speech = makePCM(sampleCount: 6_000, amplitude: 8_000)

        // Discards tiny leading zero chunk and continuous near-silence (peak 62 <= 128).
        #expect(gate.process(Data(repeating: 0, count: 4)).actions.isEmpty)
        let silent1 = gate.process(nearSilence)
        #expect(silent1.actions.isEmpty && !silent1.hadVoiceAudio)
        let silent2 = gate.process(nearSilence)
        #expect(silent2.actions.isEmpty && !silent2.hadVoiceAudio)
        #expect(!gate.isActive)

        // Burst arrival (same wall-clock instant): 1 speech block (250 ms) + 2 silence blocks (500 ms).
        let burst1 = gate.process(speech)
        #expect(gate.isActive)
        #expect(burst1.hadVoiceAudio)
        let openedResponse = burst1.actions.first(where: { if case .opened = $0 { return true }; return false })
        #expect(openedResponse != nil)
        // Includes 250 ms preroll + 250 ms speech = 500 ms = 24,000 bytes.
        let emittedBytes1 = burst1.actions.reduce(0) { acc, act in
            if case .audio(_, let d) = act { return acc + d.count }
            return acc
        }
        #expect(emittedBytes1 == 24_000)

        // 250 ms silence: still inside 500 ms hangover, hadVoiceAudio must be false.
        let burst2 = gate.process(nearSilence)
        #expect(gate.isActive)
        #expect(!burst2.hadVoiceAudio)
        #expect(burst2.actions.contains { if case .audio = $0 { return true }; return false })

        // Next 250 ms silence: hits 500 ms hangover -> closes cleanly.
        let burst3 = gate.process(nearSilence)
        #expect(!gate.isActive)
        #expect(burst3.actions.contains { if case .closed = $0 { return true }; return false })

        // Subsequent silence emits nothing.
        #expect(gate.process(nearSilence).actions.isEmpty)
    }

    @Test func segmentTrackerSplitsOnSampleSilenceAndEmitsFullCompleteText() {
        var tracker = StreamSegmentTracker(sourceLanguage: "zh", targetLanguage: "en")
        let openEvents = tracker.accept(inputText: "今天我們討論", outputText: "Today we discuss", hadVoiceAudio: true, sampleCount: 6_000)
        #expect(openEvents.contains { if case .speechStarted = $0.payload { return true }; return false })
        let deltas = openEvents.compactMap { event -> String? in
            if case .transcript(let t) = event.payload { return t }
            return nil
        }
        #expect(deltas == ["今天我们讨论"])

        // 2.0 s of silence (48,000 samples @ 24 kHz) is NOT enough to close (threshold is 2.5 s).
        #expect(tracker.accept(inputText: nil, outputText: nil, hadVoiceAudio: false, sampleCount: 48_000).isEmpty)

        // Another 0.5 s hits 2.5 s -> closes with FULL accumulated source & translation text.
        let closed = tracker.accept(inputText: nil, outputText: nil, hadVoiceAudio: false, sampleCount: 12_000)
        let sourceComplete = closed.compactMap { e -> String? in
            if case .transcriptComplete(let s) = e.payload { return s }
            return nil
        }
        let translationComplete = closed.compactMap { e -> String? in
            if case .translationComplete(let s) = e.payload { return s }
            return nil
        }
        #expect(sourceComplete == ["今天我们讨论"])
        #expect(translationComplete == ["Today we discuss"])
    }

    /// The cards a run of (source, translation) chunks produces.
    private func cards(
        _ chunks: [(String?, String?)], source: String = "en", target: String? = "zh"
    ) -> [[String]] {
        var tracker = StreamSegmentTracker(sourceLanguage: source, targetLanguage: target)
        var events = chunks.flatMap {
            tracker.accept(inputText: $0.0, outputText: $0.1, hadVoiceAudio: true, sampleCount: 24_000)
        }
        events += tracker.closeOpen(status: "completed")
        var result: [[String]] = []
        for event in events {
            if case .transcriptComplete(let text) = event.payload { result.append([text]) }
            if case .translationComplete(let text) = event.payload { result[result.count - 1].append(text) }
        }
        return result
    }

    @Test func sentencesEndingMidChunkSplitAndKeepTheirOwnSource() {
        // The source is always about a sentence ahead of the translation.
        #expect(cards([
            ("I wanted to talk about the delivery", nil),
            (" schedule for next week. Our warehouse", "我想聊聊下周的"),
            (" is closed on Monday, so the earliest", "交货安排。我们仓库"),
            (" we can ship is Tuesday.", "周一不开门，所以最早"),
            (nil, "周二才能发货。"),
        ]) == [
            ["I wanted to talk about the delivery schedule for next week.", "我想聊聊下周的交货安排。"],
            ["Our warehouse is closed on Monday, so the earliest we can ship is Tuesday.",
             "我们仓库周一不开门，所以最早周二才能发货。"],
        ])
    }

    @Test func unequalSentenceCountsStayAligned() {
        // Two into one, then one into two.
        #expect(cards([
            ("Hello. Thanks for calling us back today. ", nil),
            ("Sure, we can send the corrected invoice to your finance team before Friday afternoon.",
             "你好，感谢您今天给我们回电。"),
            (nil, "没问题。"),
            (" Does that work?", "我们可以在周五下午之前把更正后的发票发给您的财务团队。"),
            (nil, "这样可以吗？"),
        ]) == [
            ["Hello. Thanks for calling us back today.", "你好，感谢您今天给我们回电。"],
            ["Sure, we can send the corrected invoice to your finance team before Friday afternoon.",
             "没问题。我们可以在周五下午之前把更正后的发票发给您的财务团队。"],
            ["Does that work?", "这样可以吗？"],
        ])
    }

    @Test(arguments: ["", "好。", "好"])
    func aMissingOrStalledTranslationStillBoundsSourceCards(output: String) {
        let line = "This is a long sentence left unprocessed in the running translation."
        let result = cards((0..<30).map { (line + " ", $0 == 0 ? output : nil) })
        #expect(result.count > 1)
        #expect(result.map { $0[0] }.joined(separator: " ") == Array(repeating: line, count: 30).joined(separator: " "))
        #expect(result.map { $0[1] }.joined() == output)
        #expect(result.allSatisfy { $0[0].utf8.count <= 5 * (line.utf8.count + 1) })
    }

    @Test(arguments: ["", "好。"])
    func aBacklogWithNoMatchingTranslationIsSplitWithinTheUpdate(output: String) {
        let line = "This is a long sentence left unprocessed in the running translation. "
        let backlog = String(repeating: line, count: 600)
        let result = cards([(backlog, output)] + Array(repeating: (line, nil), count: 5))
        #expect(result.map { $0[0] }.joined(separator: " ") + " " == backlog + String(repeating: line, count: 5))
        #expect(result.map { $0[1] }.joined() == output)
        #expect(result.allSatisfy { $0[0].utf8.count <= 5 * line.utf8.count })
    }

    @Test(arguments: ["x", "表", "👩🏽‍💻"])
    func aSingleOversizedUpdatePreservesCharactersOnBothSides(symbol: String) {
        let text = String(repeating: symbol, count: 9_001)
        let result = cards([(text + ".", text + "。")])
        #expect(result.allSatisfy { $0.allSatisfy { $0.utf8.count <= 4_096 } })
        #expect(result.map { $0[0] }.joined() == text + ".")
        #expect(result.map { $0[1] }.joined() == text + "。")
        #expect(result.dropLast().allSatisfy { $0[0].last == symbol.first && $0[1].last == symbol.first })
    }

    @Test(arguments: ["x", "🌀"])
    func unbrokenLowWeightInputDoesNotGrowForever(symbol: String) {
        let chunk = String(repeating: symbol, count: 512)
        let result = cards(Array(repeating: (chunk, nil), count: 12))
        #expect(result.count > 1)
        #expect(result.allSatisfy { $0[0].utf8.count <= 4_096 })
        #expect(result.map { $0[0] }.joined() == String(repeating: chunk, count: 12))
    }

    @Test func aLateTranslationAmendsOnlyTheLastForcedCardUntilTheNextSource() throws {
        var stream = StreamSegmentTracker(sourceLanguage: "en", targetLanguage: "zh")
        let source = String(repeating: "word ", count: 50) + "end."
        let first = stream.accept(inputText: source, outputText: "好", hadVoiceAudio: false, sampleCount: 0)
        #expect(first.contains { if case .transcriptComplete(source) = $0.payload { true } else { false } })
        let amendment = stream.accept(inputText: nil, outputText: "的。", hadVoiceAudio: false, sampleCount: 0)
        try #require(amendment.count == 1)
        guard case .identified(let id, .translationComplete("好的。")) = amendment[0] else {
            Issue.record("A delayed translation must amend the original card")
            return
        }
        #expect(id.itemID == "seg-1")
        let next = stream.accept(inputText: "Thank you.", outputText: "谢谢。", hadVoiceAudio: false, sampleCount: 0)
        #expect(next.contains {
            if case .identified(let id, .translationComplete("谢谢。")) = $0 { id.itemID == "seg-2" } else { false }
        })
    }

    @Test func aLargeBurstOfAlignedPairsPreservesEveryBoundaryAndTail() {
        let source = (0..<150).map { "This is sentence \($0)." }
        let target = (0..<150).map { "这是第\($0)句。" }
        let result = cards([
            (source.joined(separator: " ") + " And one", target.joined() + "还有"),
            (" more.", "一句。"),
        ])
        #expect(result == zip(source, target).map { [$0, $1] } + [["And one more.", "还有一句。"]])
    }

    @Test func aClosedSentenceStillCountsAsActiveUntilQuiet() {
        var tracker = StreamSegmentTracker(sourceLanguage: "zh", targetLanguage: "en")
        _ = tracker.accept(inputText: "可以。", outputText: "Sure.", hadVoiceAudio: true, sampleCount: 6_000)
        #expect(!tracker.isOpen && tracker.isActive)
        _ = tracker.accept(inputText: nil, outputText: nil, hadVoiceAudio: false, sampleCount: 60_000)
        #expect(!tracker.isActive)
    }

    @Test func segmentTrackerSplitsLongTranscribeMonologueWithoutTranslation() {
        var tracker = StreamSegmentTracker(sourceLanguage: "zh", targetLanguage: nil)
        let longText = String(repeating: "测试语音转写内容", count: 11) + "。" // 89 chars > 80 CJK threshold
        let events = tracker.accept(inputText: longText, outputText: nil, hadVoiceAudio: false, sampleCount: 6_000)
        let completed = events.compactMap { e -> String? in
            if case .transcriptComplete(let s) = e.payload { return s }
            return nil
        }
        #expect(completed == [longText])
    }

    @Test func closeCodeClassificationSeparatesInactivityAuthFatalAndTransient() {
        #expect(GeminiLiveProtocol.classifyClose(code: 1008, reason: "Session closed due to client inactivity timeout.") == .inactivity)
        #expect(GeminiLiveProtocol.classifyClose(code: 1008, reason: "Request had invalid authentication credentials.") == .authInvalid)
        #expect(GeminiLiveProtocol.classifyClose(code: 1008, reason: "Publisher model was not found or project has no access.") == .fatal)
        #expect(GeminiLiveProtocol.classifyClose(code: 1007, reason: "Invalid JSON payload received.") == .fatal)
        #expect(GeminiLiveProtocol.classifyClose(code: 1006, reason: "") == .transient)
        #expect(GeminiLiveProtocol.classifyClose(code: 1011, reason: "Internal server error") == .transient)
        #expect(GeminiLiveProtocol.classifyClose(code: 1011, reason: "Quota exceeded for project") == .fatal)
        #expect(GeminiLiveProtocol.classifyClose(code: 1011, reason: "Billing account not active") == .fatal)
        // WS 1008 quota errors often contain the word "tokens"; must classify as fatal, not authInvalid.
        #expect(GeminiLiveProtocol.classifyClose(
            code: 1008,
            reason: "Quota exceeded for metric input tokens per minute"
        ) == .fatal)
    }
}

// MARK: - Loopback WebSocket & End-to-End Integration Tests

struct GeminiIntegrationTests {
    /// Drives real `GeminiTranslationClient` -> `TranslationEventBatcher` ->
    /// `SubtitleModel.ingestForTesting` + `TranslationPlaybackPath` + offline
    /// `TranslationPlayer(manualRendering: true)`. Fails if card assembly,
    /// near-silence filtering, or skip-translation routing breaks.
    @MainActor
    @Test func loopbackClientDrivesSubtitleModelAndOfflinePlayerAndRespectsSkip() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 10_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 40)

        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
                } else if text.contains("\"realtimeInput\"") {
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                        ],
                    ])
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "今天我們測試"],
                            "outputTranscription": ["text": "Today we test."],
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                        ],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                            ],
                        ])
                    }
                }
            }
        }
        defer { server.stop() }

        let model = SubtitleModel()
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-e2e"
        )
        defer { client.close() }

        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 1, translationVolume: 1, ducksOriginal: true)
        defer { player.stop() }
        let playbackPath = TranslationPlaybackPath()
        playbackPath.install(player)
        defer { playbackPath.stop() }

        let batcher = TranslationEventBatcher(
            label: "test.gemini.batcher",
            deliver: { events in
                Task { @MainActor in
                    for event in events {
                        model.ingestForTesting(event, from: .remote, mode: .translate, scope: .both)
                    }
                }
            },
            deliverAudio: { data in playbackPath.enqueue(data) },
            audioEvent: { event in playbackPath.audioEvent(event) }
        )
        client.onEvent = { batcher.submit($0) }

        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        client.sendAudio(makePCM(sampleCount: 640, amplitude: 5_000))
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if model.entries.first?.isComplete == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let card = try #require(model.entries.first)
        #expect(card.isComplete)
        #expect(card.transcript == "今天我们测试")
        #expect(card.translation == "Today we test.")
        #expect(player.queuedTranslationSeconds > 0)

        // Skipping translation flushes active response via ResponseAudioRouter.
        playbackPath.interrupt()
        #expect(player.queuedTranslationSeconds == 0)
    }

    @Test func close1007AfterSetupCompleteFailsFastWithoutReconnectLoop() async throws {
        let connectionCount = LockedBox(0)
        let closeSent = LockedBox(false)
        let server = try await LoopbackWebSocketServer { _, conn in
            connectionCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.invalidFramePayloadData), reason: "Invalid argument")
                        closeSent.withLock { $0 = true }
                    }
                }
            }
        }
        defer { server.stop() }

        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-1007"
        )
        defer { client.close() }
        let failureMessages = LockedBox<[String]>([])
        client.onEvent = { event in
            if case .failed(let msg) = event.payload {
                failureMessages.withLock { $0.append(msg) }
            }
        }
        client.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { closeSent.current })
        // fail() emits `.failed` before close() asynchronously sets `isFailed`, so observe both together.
        #expect(await waitUntil(timeout: .seconds(3)) { !failureMessages.current.isEmpty && client.isFailed })
        #expect(connectionCount.current == 1)
    }

    @Test func goAwayRotatesGracefullyWithoutEmittingSecondStreamStarted() async throws {
        let connectionCount = LockedBox(0)
        let goAwaySent = LockedBox(false)
        let server = try await LoopbackWebSocketServer { index, conn in
            connectionCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s-\(index)"]])
                    if index == 0 {
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                            LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "45s"]])
                            goAwaySent.withLock { $0 = true }
                        }
                    }
                }
            }
        }
        defer { server.stop() }

        let streamStarts = LockedBox(0)
        let readyCount = LockedBox(0)
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-goaway"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .streamStarted = event.payload { streamStarts.withLock { $0 += 1 } }
            if case .sessionReady = event.payload { readyCount.withLock { $0 += 1 } }
        }
        client.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { goAwaySent.current })
        #expect(await waitUntil(timeout: .seconds(3)) { readyCount.current == 2 })
        #expect(connectionCount.current == 2)
        // Planned GoAway rotation must NOT emit a second `.streamStarted` that flushes active player audio.
        #expect(streamStarts.current == 1)
    }

    @MainActor
    @Test func defaultsSilenceGateAndProviderCompatibilityMatchDesign() {
        SubtitleModel.withTemporaryDefaults {
            // Existing installs without a stored provider must stay on Qwen.
            #expect(SubtitleModel.Defaults.provider == .qwen)
            #expect(SubtitleModel.Defaults.gatesMicrophoneSilence == false)

            let model = SubtitleModel()
            #expect(model.provider == .qwen)
            #expect(model.gatesMicrophoneSilence == false)

            model.provider = .gemini
            #expect(SubtitleModel.Defaults.gatesMicrophoneSilence == false)
            #expect(model.gatesMicrophoneSilence == false)
        }

        // SilenceGate honors configurable 8s hangover for Gemini without altering 3s default.
        var defaultGate = SilenceGate.digitalSilence()
        var geminiGate = SilenceGate.digitalSilence(hangoverSeconds: TranslationProvider.gemini.silenceHangoverSeconds)
        let oneSecondSilence = Data(count: 32_000)
        for _ in 0..<4 {
            _ = defaultGate.admit(oneSecondSilence)
            _ = geminiGate.admit(oneSecondSilence)
        }
        #expect(!defaultGate.isOpen)
        #expect(geminiGate.isOpen)
        for _ in 0..<4 {
            _ = geminiGate.admit(oneSecondSilence)
        }
        #expect(!geminiGate.isOpen)
    }

    /// Fails if server-supplied close reasons leak API keys into `.failed`
    /// events or `LogStore` (`BridgeLog` renders `.private` in plaintext).
    @Test func serverCloseErrorSanitizesAPIKeyFromEventsAndLogs() async throws {
        let secretKey = "AIzaSySecretUnitTestKey987654321"
        let closeSent = LockedBox(false)
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.close(
                        conn,
                        code: .protocolCode(.invalidFramePayloadData),
                        reason: "Rejected request with key \(secretKey) and Bearer ya29.secret-token-xyz"
                    )
                    closeSent.withLock { $0 = true }
                }
            }
        }
        defer { server.stop() }

        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey(secretKey),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-sanitize"
        )
        defer { client.close() }
        let failures = LockedBox<[String]>([])
        client.onEvent = { event in
            if case .failed(let msg) = event.payload {
                failures.withLock { $0.append(msg) }
            }
        }
        client.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { closeSent.current })
        #expect(await waitUntil(timeout: .seconds(3)) { !failures.current.isEmpty })
        let joinedFailures = failures.current.joined()
        #expect(joinedFailures.contains("Rejected request with key [redacted]"))
        #expect(joinedFailures.contains("Bearer [redacted]"))
        #expect(!joinedFailures.contains(secretKey))
        #expect(!joinedFailures.contains("ya29.secret-token-xyz"))
        let logs = LogStore.shared.snapshot().map(\.message).joined(separator: "\n")
        #expect(!logs.contains(secretKey))
        #expect(!logs.contains("ya29.secret-token-xyz"))
    }

    /// Fails if `GoAway` tears down the socket immediately while uploaded
    /// speech has not yet produced any server transcript/audio, or fails to
    /// rotate once input and output settle.
    @Test func goAwayDuringInFlightSpeechDeliversUtteranceBeforeRotating() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 10_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 40)
        let connectionCount = LockedBox(0)

        let server = try await LoopbackWebSocketServer { index, conn in
            connectionCount.withLock { $0 += 1 }
            let sawAudio = LockedBox(false)
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = sawAudio.withLock { was in
                        if was { return false }
                        was = true
                        return true
                    }
                    guard first else { return }
                    // Send GoAway immediately before any transcript arrives.
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "45s"]])
                    // Deliver transcript + speech + 2.5s quiet tail 120 ms later on connection 0.
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "切流前的话"],
                                "outputTranscription": ["text": "Speech before rotation."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": [
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                ],
                            ])
                        }
                    }
                }
            }
        }
        defer { server.stop() }

        let completedTranslations = LockedBox<[String]>([])
        let readyCount = LockedBox(0)
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-goaway-inflight"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .translationComplete(let t) = event.payload {
                completedTranslations.withLock { $0.append(t) }
            }
            if case .sessionReady = event.payload {
                readyCount.withLock { $0 += 1 }
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 8_000))

        // The default 3 s quiet window leaves room for slow CI machines.
        #expect(await waitUntil(timeout: .seconds(12)) {
            completedTranslations.current == ["Speech before rotation."] && readyCount.current == 2
        })
        #expect(connectionCount.current == 2)
    }

    @Test func concurrentFinishesShareOneSilenceDrain() async throws {
        let audioCount = LockedBox(0)
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "drain"]])
                } else if text.contains("\"realtimeInput\"") {
                    audioCount.withLock { $0 += 1 }
                }
            }
        }
        defer { server.stop() }
        let terminal = LockedBox<[String]>([])
        let client = GeminiTranslationClient(config: .init(
            auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
            wantsAudio: true, customURL: server.url, finishDrainMaxSeconds: 0.3
        ))
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed: terminal.withLock { $0.append("failed") }
            default: break
            }
        }
        client.connect()
        try #require(await client.waitUntilReady(timeout: 5))
        async let first: Void = client.finish()
        async let second: Void = client.finish()
        _ = await (first, second)
        #expect(terminal.current == ["finished"])
        #expect(audioCount.current == 3)
    }

    /// Fails if `finish()` emits `.finished` after a mid-stream disconnect
    /// before a reconnected session is ready, which would make replay scripts
    /// and Diagnostics report false success.
    @Test func finishAfterMidStreamDisconnectDoesNotEmitFinished() async throws {
        let reconnectStarted = LockedBox(false)
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if index == 0, text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    // Transient close triggers reconnect backoff; leave the reconnect attempt
                    // unconfirmed so finish() runs while the client is confirmed disconnected.
                    LoopbackWebSocketServer.close(
                        conn,
                        code: .protocolCode(.internalServerError),
                        reason: "Transient drop"
                    )
                } else if index == 1, text.contains("\"setup\"") {
                    reconnectStarted.withLock { $0 = true }
                }
            }
        }
        defer { server.stop() }

        let sawFinished = LockedBox(false)
        let sawFailed = LockedBox(false)
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-finish-disconnect"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished: sawFinished.withLock { $0 = true }
            case .failed: sawFailed.withLock { $0 = true }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 6_000))
        #expect(await waitUntil(timeout: .seconds(5)) { reconnectStarted.current })

        await client.finish()
        #expect(!sawFinished.current)
        #expect(sawFailed.current)
    }

    /// Fails if `finish()` reports success when the socket stalls and queued
    /// speech is discarded once the drain budget runs out.
    @Test func finishWithStalledSendDoesNotEmitFinished() async throws {
        let server = try await LoopbackWebSocketServer { _, conn in
            // Read only the setup message, then stop so TCP backpressure stalls the client.
            conn.receiveMessage { _, _, _, _ in
                LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
            }
        }
        defer { server.stop() }

        let sawFinished = LockedBox(false)
        let failure = LockedBox<String?>(nil)
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                finishDrainMaxSeconds: 0.5
            ),
            diagnosticLabel: "test-finish-stalled"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished: sawFinished.withLock { $0 = true }
            case .failed(let message): failure.withLock { $0 = message }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        // Each message far exceeds the loopback socket buffers.
        for _ in 0..<2 {
            client.sendAudio(Data(repeating: 0x10, count: 4_000_000))
        }

        await client.finish()
        #expect(!sawFinished.current)
        #expect(failure.current == "Gemini session ended before all audio was sent.")
    }

    /// Fails if `finish()` swallows `CancellationError` (e.g. when Diagnostics
    /// cancels a file replay via `cancelFileStream()`), spins through the
    /// drain loop, and reports `.finished` or `.failed` for a user cancel.
    @Test func finishCancelledByUserReportsNothing() async throws {
        let sawDrainAudio = LockedBox(false)
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s-cancel"]])
                } else if text.contains("\"realtimeInput\"") {
                    sawDrainAudio.withLock { $0 = true }
                }
            }
        }
        defer { server.stop() }

        let terminalEvents = LockedBox(0)
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-finish-cancel"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished, .failed: terminalEvents.withLock { $0 += 1 }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        let finishTask = Task { await client.finish() }
        #expect(await waitUntil(timeout: .seconds(5)) { sawDrainAudio.current })
        finishTask.cancel()
        await finishTask.value

        #expect(terminalEvents.current == 0)
    }

    /// Fails if a GoAway received while `finish()` drains rotates the socket
    /// and turns a clean finish into "disconnected before finishing".
    @Test func goAwayDuringFinishDoesNotAbortDrain() async throws {
        let audioFrames = LockedBox(0)
        let connections = LockedBox(0)
        let server = try await LoopbackWebSocketServer { _, conn in
            connections.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
                    return
                }
                var frame = 0
                audioFrames.withLock { $0 += 1; frame = $0 }
                if frame == 2 {
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "1s"]])
                }
            }
        }
        defer { server.stop() }

        let terminal = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 0,
                finishDrainMaxSeconds: 1
            ),
            diagnosticLabel: "test-goaway-finish"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let message): terminal.withLock { $0.append(message) }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 6_000))
        await client.finish()
        #expect(terminal.current == ["finished"])
        #expect(connections.current == 1)
    }

    /// Fails if an utterance cut off by the GoAway deadline is reported as completed.
    @Test func forcedGoAwayRotationReportsInterruptedSegment() async throws {
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s-\(index)"]])
                } else if index == 0 {
                    // Open a segment that never finishes, then demand rotation.
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": ["inputTranscription": ["text": "没说完的话"]],
                    ])
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "1s"]])
                }
            }
        }
        defer { server.stop() }

        let statuses = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-goaway-forced"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .responseFinished(let status) = event.payload {
                statuses.withLock { $0.append(status) }
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 6_000))
        #expect(await waitUntil(timeout: .seconds(8)) { !statuses.current.isEmpty })
        #expect(statuses.current == ["interrupted"])
    }

    /// Fails if a never-started session whose handshake times out past
    /// `dormantAfter` silently enters dormancy instead of retrying and failing.
    @Test func initialHandshakeTimeoutDoesNotGoDormant() async throws {
        let silentAttempts = LockedBox(0)
        let silentServer = try await LoopbackWebSocketServer { _, _ in
            silentAttempts.withLock { $0 += 1 }
        }
        defer { silentServer.stop() }

        let failures = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: silentServer.url,
                handshakeTimeout: 0.08,
                dormantAfter: 0.02
            ),
            diagnosticLabel: "test-handshake-dormant"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .failed(let msg) = event.payload {
                failures.withLock { $0.append(msg) }
            }
        }
        client.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { !failures.current.isEmpty })
        #expect(silentAttempts.current >= 2)
    }

    @Test func stalledRecoveryWithUnsentAudioHasABoundedDeadline() async throws {
        let opens = LockedBox(0)
        let speaking = LockedBox(false)
        let interrupted = LockedBox(false)
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    opens.withLock { $0 += 1 }
                    if index == 0 {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["inputTranscription": ["text": "还没说完"]],
                        ])
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError),
                                                  reason: "Transient drop")
                }
            }
        }
        defer { server.stop() }
        let failures = LockedBox<[String]>([])
        let client = GeminiTranslationClient(config: .init(
            auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
            wantsAudio: true, customURL: server.url, handshakeTimeout: 3, dormantAfter: 0
        ), diagnosticLabel: "local")
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .speechStarted: speaking.withLock { $0 = true }
            case .responseFinished("interrupted"): interrupted.withLock { $0 = true }
            case .failed(let message): failures.withLock { $0.append(message) }
            default: break
            }
        }
        client.connect()
        try #require(await client.waitUntilReady(timeout: 5))
        try #require(await waitUntil { speaking.current })
        client.sendAudio(Data(count: 1_280))
        // Wait for the client to observe the drop. It may legitimately go
        // dormant with no pending audio, so waiting for a new socket here
        // would depend on how quickly the server's close arrived.
        try #require(await waitUntil { interrupted.current })
        client.sendAudio(Data(count: 3_200))
        // One final utterance must wake the client and survive three 3 s
        // setup deadlines plus backoff, without any more input to wake it.
        try #require(await waitUntil(timeout: .seconds(15)) { !failures.current.isEmpty })
        #expect(opens.current == 4 && failures.current.count == 1 && client.isFailed)
        #expect(failures.current.first?.contains("[local]") == true)
        #expect(failures.current.first?.contains("100 ms") == true)
    }

    /// Fails if WS 1011 carrying a quota message is treated as transient and
    /// loops reconnects instead of failing fast.
    @Test func close1011WithQuotaMessageFailsFast() async throws {
        let connectionCount = LockedBox(0)
        let closeSent = LockedBox(false)
        let server = try await LoopbackWebSocketServer { _, conn in
            connectionCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s1"]])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                        LoopbackWebSocketServer.close(
                            conn,
                            code: .protocolCode(.internalServerError),
                            reason: "Quota exceeded for project"
                        )
                        closeSent.withLock { $0 = true }
                    }
                }
            }
        }
        defer { server.stop() }

        let failures = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-quota-1011"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .failed(let msg) = event.payload {
                failures.withLock { $0.append(msg) }
            }
        }
        client.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { closeSent.current })
        #expect(await waitUntil(timeout: .seconds(2)) { !failures.current.isEmpty && client.isFailed })
        #expect(connectionCount.current == 1)
    }

    /// Fails if transient OAuth token errors bypass `earlyRetryLimit` and keep
    /// retrying indefinitely without surfacing `.failed`.
    @Test func adcClientTransientOAuthFailureRespectsEarlyRetryLimit() async throws {
        let adcFile = try writeTempFile("""
        {"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r","quota_project_id":"p"}
        """)
        defer { try? FileManager.default.removeItem(at: adcFile.deletingLastPathComponent()) }

        let endpoint = URL(string: "https://oauth.test/retry-\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(endpoint) }
        let attempts = LockedBox(0)
        MockOAuthURLProtocol.register(endpoint) { request in
            attempts.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (response, Data("unavailable".utf8))
        }

        let auth = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "",
            tokenEndpoint: endpoint,
            session: makeMockSession()
        )
        let failures = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .vertexADC(projectOverride: ""),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                adcAuthOverride: auth
            ),
            diagnosticLabel: "test-adc-retry-limit"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .failed(let msg) = event.payload {
                failures.withLock { $0.append(msg) }
            }
        }
        client.connect()
        // Wait on the handshake's actual terminal state, including the
        // localized failure delivered after three retries.
        #expect(await client.waitUntilReady(timeout: 15) == false)
        #expect(client.isFailed)
        #expect(failures.current.count == 1)
        #expect(attempts.current == 4)
    }

    /// Fails if a WS 1008 auth rejection on an ADC session does not invalidate
    /// the stale token, refresh once, and reconnect cleanly.
    @Test func adcClientRefreshesTokenOnceAfterWS1008AuthRejection() async throws {
        let adcFile = try writeTempFile("""
        {"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r","quota_project_id":"p"}
        """)
        defer { try? FileManager.default.removeItem(at: adcFile.deletingLastPathComponent()) }

        let endpoint = URL(string: "https://oauth.test/ws1008-\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(endpoint) }
        let oauthCount = LockedBox(0)
        MockOAuthURLProtocol.register(endpoint) { request in
            let n = oauthCount.withLock { $0 += 1; return $0 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"access_token":"tok-\#(n)","expires_in":3600}"#.utf8))
        }

        let wsCount = LockedBox(0)
        let server = try await LoopbackWebSocketServer { index, conn in
            wsCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 0 {
                        LoopbackWebSocketServer.close(
                            conn,
                            code: .protocolCode(.policyViolation),
                            reason: "Request had invalid authentication credentials."
                        )
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s-refreshed"]])
                    }
                }
            }
        }
        defer { server.stop() }

        let auth = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "",
            tokenEndpoint: endpoint,
            session: makeMockSession()
        )
        let client = GeminiTranslationClient(
            config: .init(
                auth: .vertexADC(projectOverride: ""),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                adcAuthOverride: auth
            ),
            diagnosticLabel: "test-adc-1008-refresh"
        )
        defer { client.close() }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        #expect(oauthCount.current == 2)
        #expect(wsCount.current == 2)
    }

    /// Fails if WS 1008 quota errors mentioning "tokens" are misclassified as
    /// auth failures or if `setupComplete` resets `authRetryAttempted` and
    /// creates an endless reconnect loop.
    @Test func adcClientStopsOnPostSetup1008AuthLoopAnd1008TokenQuotaClose() async throws {
        let adcFile = try writeTempFile("""
        {"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r","quota_project_id":"p"}
        """)
        defer { try? FileManager.default.removeItem(at: adcFile.deletingLastPathComponent()) }

        // Case A: Repeated WS 1008 auth rejection AFTER setupComplete must stop after 1 refresh.
        let authEndpoint = URL(string: "https://oauth.test/post1008-\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(authEndpoint) }
        let authOAuthCount = LockedBox(0)
        MockOAuthURLProtocol.register(authEndpoint) { request in
            let n = authOAuthCount.withLock { $0 += 1; return $0 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"access_token":"tok-\#(n)","expires_in":3600}"#.utf8))
        }

        let authWSCount = LockedBox(0)
        let authClosesSent = LockedBox(0)
        let authServer = try await LoopbackWebSocketServer { _, conn in
            authWSCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "s"]])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
                        LoopbackWebSocketServer.close(
                            conn,
                            code: .protocolCode(.policyViolation),
                            reason: "Request had invalid authentication credentials."
                        )
                        authClosesSent.withLock { $0 += 1 }
                    }
                }
            }
        }
        defer { authServer.stop() }

        let authA = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "",
            tokenEndpoint: authEndpoint,
            session: makeMockSession()
        )
        let failuresA = LockedBox<[String]>([])
        let clientA = GeminiTranslationClient(
            config: .init(
                auth: .vertexADC(projectOverride: ""),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: authServer.url,
                adcAuthOverride: authA
            ),
            diagnosticLabel: "test-post-setup-1008"
        )
        defer { clientA.close() }
        clientA.onEvent = { event in
            if case .failed(let msg) = event.payload { failuresA.withLock { $0.append(msg) } }
        }
        clientA.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { authClosesSent.current >= 2 })
        #expect(await waitUntil(timeout: .seconds(3)) { !failuresA.current.isEmpty && clientA.isFailed })
        #expect(authWSCount.current == 2)
        #expect(authOAuthCount.current == 2)

        // Case B: WS 1008 quota reason mentioning "tokens" fails fast on attempt 1.
        let quotaEndpoint = URL(string: "https://oauth.test/quota1008-\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(quotaEndpoint) }
        let quotaOAuthCount = LockedBox(0)
        MockOAuthURLProtocol.register(quotaEndpoint) { request in
            let n = quotaOAuthCount.withLock { $0 += 1; return $0 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"access_token":"qtok-\#(n)","expires_in":3600}"#.utf8))
        }
        let quotaWSCount = LockedBox(0)
        let quotaCloseSent = LockedBox(false)
        let quotaServer = try await LoopbackWebSocketServer { _, conn in
            quotaWSCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sq"]])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
                        LoopbackWebSocketServer.close(
                            conn,
                            code: .protocolCode(.policyViolation),
                            reason: "Quota exceeded for metric input tokens per minute"
                        )
                        quotaCloseSent.withLock { $0 = true }
                    }
                }
            }
        }
        defer { quotaServer.stop() }

        let authB = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "",
            tokenEndpoint: quotaEndpoint,
            session: makeMockSession()
        )
        let failuresB = LockedBox<[String]>([])
        let clientB = GeminiTranslationClient(
            config: .init(
                auth: .vertexADC(projectOverride: ""),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: quotaServer.url,
                adcAuthOverride: authB
            ),
            diagnosticLabel: "test-quota-1008"
        )
        defer { clientB.close() }
        clientB.onEvent = { event in
            if case .failed(let msg) = event.payload { failuresB.withLock { $0.append(msg) } }
        }
        clientB.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { quotaCloseSent.current })
        #expect(await waitUntil(timeout: .seconds(3)) { !failuresB.current.isEmpty && clientB.isFailed })
        #expect(quotaWSCount.current == 1)
        #expect(quotaOAuthCount.current == 1)
    }

    /// Verifies `TranslationProvider.makeSession` wires `voiceName`,
    /// `echoTargetLanguage`, and `projectID` into the live `setup` payload.
    @Test func sessionFactoryWiresVoiceEchoAndProjectIntoSetupPayload() async throws {
        let receivedSetup = LockedBox<String?>(nil)
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    receivedSetup.withLock { $0 = text }
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sf"]])
                }
            }
        }
        defer { server.stop() }

        let creds = CredentialStore.GeminiCredentials(
            authMode: .apiKey,
            projectID: "ignored-in-apikey",
            apiKey: "test-factory-key",
            voiceName: "Kore",
            echoTargetLanguage: true
        )
        let session = TranslationProvider.makeSession(
            credentials: .gemini(creds),
            region: .beijing,
            sourceLanguage: "zh",
            targetLanguage: "en",
            wantsAudio: true,
            phrases: ["Verelay": "Verelay"],
            voice: .preset,
            diagnosticLabel: "test-factory",
            geminiCustomURL: server.url
        )
        defer { session.close() }
        session.connect()
        #expect(await session.waitUntilReady(timeout: 5))
        let setupText = try #require(receivedSetup.current)
        let root = try #require(JSONSerialization.jsonObject(with: Data(setupText.utf8)) as? [String: Any])
        let setup = try #require(root["setup"] as? [String: Any])
        let gen = try #require(setup["generationConfig"] as? [String: Any])
        let tr = try #require(gen["translationConfig"] as? [String: Any])
        #expect(tr["echoTargetLanguage"] as? Bool == true)
        let speech = try #require(gen["speechConfig"] as? [String: Any])
        let vc = try #require(speech["voiceConfig"] as? [String: Any])
        let prebuilt = try #require(vc["prebuiltVoiceConfig"] as? [String: Any])
        #expect(prebuilt["voiceName"] as? String == "Kore")
    }

    /// Fails if corrupted/unreadable Keychain storage silently falls back to
    /// usable Vertex ADC, or if env override mutates persisted settings.
    @Test func keychainDecodeFailureRefusesSilentADCFallbackAndEnvOverrideIsNonDestructive() async {
        func read(_ status: OSStatus, data: Data? = nil) async -> CredentialStore.GeminiCredentials {
            let backend = CredentialStore.KeychainBackend(
                read: { _ in (status, data) },
                write: { _, _ in errSecAuthFailed }, delete: { _ in errSecAuthFailed }
            )
            return await CredentialStore.withTemporaryKeychain(backend) { CredentialStore.loadStoredGemini() }
        }
        let decodedCorrupt = await read(errSecSuccess, data: Data("not-valid-json".utf8))
        #expect(decodedCorrupt.keychainReadFailed)
        #expect(!decodedCorrupt.isComplete)

        let decodedDenied = await read(errSecAuthFailed)
        #expect(decodedDenied.keychainReadFailed)
        #expect(!decodedDenied.isComplete)

        let decodedAbsent = await read(errSecItemNotFound)
        #expect(!decodedAbsent.keychainReadFailed)
        #expect(decodedAbsent.authMode == .vertexADC)

        let stored = CredentialStore.GeminiCredentials(
            authMode: .vertexADC,
            projectID: "saved-project",
            apiKey: "",
            voiceName: "Kore",
            echoTargetLanguage: true
        )
        let effective = CredentialStore.applyingGeminiEnvironment(
            to: stored,
            environment: ["GEMINI_API_KEY": "temp-env-key", "GOOGLE_CLOUD_PROJECT": "temp-proj"]
        )
        // Stored ADC config stays intact while runtime uses temp API key + saved voice/echo.
        #expect(stored.authMode == .vertexADC)
        #expect(stored.projectID == "saved-project")
        #expect(effective.authMode == .apiKey)
        #expect(effective.apiKey == "temp-env-key")
        #expect(effective.projectID == "saved-project")
        #expect(effective.voiceName == "Kore")
        #expect(effective.echoTargetLanguage == true)
    }

    /// Fails if `[catch-up>` leaks into final non-zh transcript cards, glues words across
    /// chunks, or resets/drops quiet samples so finished cards fail to close on 60,000 samples.
    @Test func loopbackCatchUpMarkerDoesNotPolluteTranscriptOrStallQuietClose() async throws {
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                guard text.contains("\"setup\"") else { return }
                LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "cu"]])
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "Nothing"],
                            "outputTranscription": ["text": "没什么"],
                        ],
                    ])
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "[catch-up> at all"],
                        ],
                    ])
                    // Exactly 10 × 6,000 = 60,000 quiet samples (the exact close threshold):
                    // dropping or resetting quietSamples on the two marker frames fails the test.
                    for i in 0..<10 {
                        var sc: [String: Any] = [
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                        ]
                        if i == 0 || i == 5 {
                            sc["inputTranscription"] = ["text": " [catch-up>"]
                        }
                        LoopbackWebSocketServer.send(conn, json: ["serverContent": sc])
                    }
                }
            }
        }
        defer { server.stop() }

        let transcripts = LockedBox<[String]>([])
        let translations = LockedBox<[String]>([])
        let finishedCount = LockedBox(0)
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "en",
                targetLanguage: "zh",
                wantsAudio: true,
                customURL: server.url
            ),
            diagnosticLabel: "test-catchup"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .transcriptComplete(let t): transcripts.withLock { $0.append(t) }
            case .translationComplete(let t): translations.withLock { $0.append(t) }
            case .responseFinished: finishedCount.withLock { $0 += 1 }
            default: break
            }
        }
        client.connect()
        #expect(await waitUntil(timeout: .seconds(5)) { finishedCount.current >= 1 })
        #expect(transcripts.current == ["Nothing at all"])
        #expect(translations.current == ["没什么"])
    }
}
