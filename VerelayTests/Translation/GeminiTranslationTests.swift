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
        #expect(markerOnly.inputText == " ")
        #expect(markerOnly.strippedControlMarker)
        #expect(try decodeText(input: "[catch-up>").inputText == nil)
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

    /// Fails if a whitespace-only update loses the word break, or postpones the quiet close.
    @Test func whitespaceOnlyUpdatesSeparateWordsWithoutCountingAsSpeech() {
        var tracker = StreamSegmentTracker(sourceLanguage: "en", targetLanguage: "zh")
        #expect(tracker.accept(inputText: " ", outputText: nil, hadVoiceAudio: false, sampleCount: 0).isEmpty)
        #expect(!tracker.isActive)
        _ = tracker.accept(inputText: "Nothing", outputText: "没什么", hadVoiceAudio: false, sampleCount: 0)
        _ = tracker.accept(inputText: " ", outputText: nil, hadVoiceAudio: false, sampleCount: 0)
        _ = tracker.accept(inputText: "at all", outputText: nil, hadVoiceAudio: false, sampleCount: 0)
        var closing: [TranslationEvent] = []
        for index in 0..<10 {
            closing += tracker.accept(
                inputText: index == 5 ? " " : nil, outputText: nil, hadVoiceAudio: false, sampleCount: 6_000
            )
        }
        #expect(closing.contains {
            if case .transcriptComplete("Nothing at all") = $0.payload { true } else { false }
        })
        #expect(!tracker.isActive)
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

@Suite(.serialized)
struct GeminiIntegrationTests {
    private func sendUntil(
        _ client: GeminiTranslationClient,
        frame: Data,
        interval: Duration = .milliseconds(40),
        timeout: Duration = .seconds(5),
        condition: () -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            client.sendAudio(frame)
            if condition() { return true }
            try await Task.sleep(for: interval)
            if condition() { return true }
        }
        return condition()
    }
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

    /// Reproduces the 7A27F1B1 office-noise GoAway deadlock after real speech:
    /// continuous ambient noise whose peak exceeds -50 dBFS (104) but RMS stays
    /// below -40 dBFS must satisfy `inputQuiet` and rotate gracefully once the
    /// preceding utterance has finished.
    @Test func goAwayRotatesGracefullyUnderOfficeNoiseFloor() async throws {
        var ambientSamples = [Int16](repeating: 90, count: 640)
        for i in stride(from: 0, to: 640, by: 32) { ambientSamples[i] = 280 }
        let officeNoise = Data(bytes: &ambientSamples, count: ambientSamples.count * 2)
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)

        let connCount = LockedBox(0)
        let repliedOnConn0 = LockedBox(false)
        let server = try await LoopbackWebSocketServer { index, conn in
            connCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "gn-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = repliedOnConn0.withLock { sent -> Bool in
                        if sent { return false }; sent = true; return true
                    }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "前一句。"],
                            "outputTranscription": ["text": "Prior turn."],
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
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "30s"]])
                    }
                }
            }
        }
        defer { server.stop() }

        let readyCount = LockedBox(0)
        let translations = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 0.4
            ),
            diagnosticLabel: "test-goaway-noise"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .sessionReady: readyCount.withLock { $0 += 1 }
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        // Speak first so `lastActiveInputAt` is set from real speech, then stream office noise.
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 8_000))
        #expect(await waitUntil(timeout: .seconds(5)) { translations.current == ["Prior turn."] })

        #expect(try await sendUntil(client, frame: officeNoise) { readyCount.current == 2 })
        #expect(readyCount.current == 2)
        #expect(connCount.current == 2)
    }

    /// Fails if GoAway closes the old socket while speech too quiet to count as activity
    /// has been transcribed, its card closed by silence, and its translation is still due.
    @Test func goAwayWaitsForTranslationOfQuietTranscribedSpeech() async throws {
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let seen = LockedBox(false)
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "qt-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = seen.withLock { was -> Bool in if was { return false }; was = true; return true }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": ["inputTranscription": ["text": "轻声。"]],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "30s"]])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(700)) {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["outputTranscription": ["text": "Quiet tail."]],
                        ])
                    }
                }
            }
        }
        defer { server.stop() }

        let translations = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: server.url, goAwayQuietInputWindow: 0.05
            ),
            diagnosticLabel: "test-goaway-quiet-source"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .translation(let t) = event.payload { translations.withLock { $0.append(t) } }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 200))
        #expect(await waitUntil(timeout: .seconds(4)) { translations.current == ["Quiet tail."] })
    }

    /// Fails if graceful GoAway rotation closes the old socket at `goAwayQuietInputWindow`
    /// while a delayed reply for recently uploaded speech is still in flight, or if
    /// `finishLive()` on a fresh idle rotated socket burns the full 7 s drain.
    @Test func goAwayGracefulRotationWaitsForDelayedReplyAndSkipsDrainOnIdleRotatedSocket() async throws {
        var ambientSamples = [Int16](repeating: 90, count: 640)
        for i in stride(from: 0, to: 640, by: 32) { ambientSamples[i] = 280 }
        let officeNoise = Data(bytes: &ambientSamples, count: ambientSamples.count * 2)
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)

        let conn0SpeechSeen = LockedBox(false)
        let conn1AudioFrames = LockedBox(0)
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "gd-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = conn0SpeechSeen.withLock { seen -> Bool in
                        if seen { return false }; seen = true; return true
                    }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "30s"]])
                    // Emit source-only transcript + trailing silence FIRST (at 80 ms) so
                    // `segments.isActive` returns to false before the translation arrives.
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["inputTranscription": ["text": "延迟句。"]],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": [
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                ],
                            ])
                        }
                    }
                    // Translation arrives AFTER `goAwayQuietInputWindow` (0.3 s) but within S2ST tail window (2.0 s).
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(750)) {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "outputTranscription": ["text": "Delayed tail."],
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
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    conn1AudioFrames.withLock { $0 += 1 }
                }
            }
        }
        defer { server.stop() }

        let readyCount = LockedBox(0)
        let translations = LockedBox<[String]>([])
        let terminal = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 0.3,
                finishDrainMaxSeconds: 2.0
            ),
            diagnosticLabel: "test-goaway-delayed"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .sessionReady: readyCount.withLock { $0 += 1 }
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        client.sendAudio(makePCM(sampleCount: 640, amplitude: 8_000))
        // Stream office noise for 500 ms (past the 0.3 s quiet window) — must NOT kill conn 0 before 750 ms reply.
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(40))
            client.sendAudio(officeNoise)
        }
        #expect(readyCount.current == 1)
        #expect(await waitUntil(timeout: .seconds(5)) {
            translations.current == ["Delayed tail."] && readyCount.current == 2
        })

        // Fresh rotated socket with zero input must finish immediately without draining.
        let beforeFinish = ContinuousClock.now
        await client.finishLive()
        #expect(ContinuousClock.now - beforeFinish < .seconds(1))
        #expect(terminal.current == ["finished"])
        #expect(conn1AudioFrames.current == 0)
    }

    /// Drives the real `TranslationEventBatcher` -> `SubtitleModel` + `TranslationPlaybackPath` +
    /// offline `TranslationPlayer(manualRendering: true)` pipeline across a forced GoAway handover.
    /// Fails if old in-flight audio/text is dropped, overtaken by new output, flushed by a premature
    /// `.sessionReady`, or if a draining socket's close reason leaks credentials into `LogStore`.
    @MainActor
    @Test func forcedGoAwayDrainsInFlightTailAndDeliversOrderedOldThenNew() async throws {
        let secretKey = "AIzaSyDrainingCloseSecret987654"
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000) // 0.25 s at 24 kHz
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let newAudioSeen = LockedBox(false)
        let newDelivered = LockedBox(false)

        let server = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "ho-\(index)"]])
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    guard first else { return }
                    // Short GoAway window forces immediate cutover while conn 0's reply is still in flight.
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                } else if index == 1 {
                    let first = newAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    guard first else { return }
                    // Reply IMMEDIATELY on conn 1 BEFORE conn 0 emits its delayed utterance.
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "下一句。"],
                            "outputTranscription": ["text": "Next sentence."],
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
                    newDelivered.withLock { $0 = true }

                    // Deliver conn 0's delayed reply AFTER conn 1 already replied, then close conn 0 with 1008 + secret key.
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
                        guard let oldConn = oldConnBox.current else { return }
                        LoopbackWebSocketServer.send(oldConn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "哦，没有。"],
                                "outputTranscription": ["text": "Oh, no."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(oldConn, json: [
                                "serverContent": [
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                ],
                            ])
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
                            LoopbackWebSocketServer.close(
                                oldConn,
                                code: .protocolCode(.policyViolation),
                                reason: "Session time limit exceeded for \(secretKey)"
                            )
                        }
                    }
                }
            }
        }
        defer { server.stop() }

        let model = SubtitleModel()
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 1, translationVolume: 1, ducksOriginal: true)
        defer { player.stop() }
        let playbackPath = TranslationPlaybackPath()
        playbackPath.install(player)
        defer { playbackPath.stop() }

        let timeline = LockedBox<[String]>([])
        let streamIDs = LockedBox<[String]>([])
        let failures = LockedBox<[String]>([])
        let batcher = TranslationEventBatcher(
            label: "test.goaway.handover",
            deliver: { events in
                Task { @MainActor in
                    for event in events {
                        model.ingestForTesting(event, from: .local, mode: .translate, scope: .both)
                    }
                }
            },
            deliverAudio: { data in playbackPath.enqueue(data) },
            audioEvent: { event in playbackPath.audioEvent(event) }
        )

        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey(secretKey),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-goaway-drain-order"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .sessionReady: timeline.withLock { $0.append("ready") }
            case .translationComplete(let t):
                timeline.withLock { $0.append("t:\(t)") }
                if case .identified(let id, _) = event { streamIDs.withLock { $0.append(id.streamID) } }
            case .failed(let msg): failures.withLock { $0.append(msg) }
            default: break
            }
            batcher.submit(event)
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        // Keep speaking so forced handover opens conn 1 while conn 0 drains.
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(client, frame: loud) { newDelivered.current })
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if model.entries.count == 2 && model.entries.allSatisfy(\.isComplete) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // Old reply must complete BEFORE the replacement `.sessionReady` and new reply.
        #expect(timeline.current == ["ready", "t:Oh, no.", "ready", "t:Next sentence."])
        #expect(model.entries.map(\.translation) == ["Oh, no.", "Next sentence."])
        #expect(Set(streamIDs.current).count == 2)
        // Both 0.25 s replies must remain queued in the offline player (neither flushed).
        #expect(player.queuedTranslationSeconds >= 0.45)
        #expect(failures.current.isEmpty)
        let logs = LogStore.shared.snapshot().map(\.message).joined(separator: "\n")
        #expect(!logs.contains(secretKey))
    }

    /// Fails if a cleanly dormant client resurrects on subsequent `sweep()` ticks via
    /// stale GoAway state, or fails with "disconnected before finishing" on `finishLive()`.
    @Test func dormantClientClearsPendingGoAwayAndFinishesLiveCleanly() async throws {
        let connCount = LockedBox(0)
        let closeSent = LockedBox(false)
        let server = try await LoopbackWebSocketServer { index, conn in
            connCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "dm-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "30s"]])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "inactivity timeout")
                        closeSent.withLock { $0 = true }
                    }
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
                goAwayQuietInputWindow: 0.05,
                dormantAfter: 0.12,
                sweepInterval: 0.05
            ),
            diagnosticLabel: "test-dormant-finish"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(makePCM(sampleCount: 640, amplitude: 6_000))
        #expect(await waitUntil(timeout: .seconds(5)) { closeSent.current })
        // Sleep across 6+ real sweep intervals to prove stale GoAway state cannot resurrect dormancy.
        try await Task.sleep(for: .milliseconds(350))

        #expect(connCount.current == 1)
        await client.finishLive()
        #expect(terminal.current == ["finished"])
    }

    /// Fails if a quota-rejected replacement socket during forced handover aborts the old
    /// drain, flushes already-delivered old audio via a second `.streamStarted` on recovery,
    /// overflows the replay buffer while waiting for the old slot, or fails `finishLive()`.
    @MainActor
    @Test func forcedGoAwayReplacementQuotaRejectionPreservesAudioAndRecovers() async throws {
        let speechPCM = makePCM(sampleCount: 12_000, amplitude: 8_000) // 0.5 s at 24 kHz
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let conn1Rejected = LockedBox(false)
        let conn2AudioFrames = LockedBox(0)

        let server = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        conn1Rejected.withLock { $0 = true }
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
                            guard let oldConn = oldConnBox.current else { return }
                            LoopbackWebSocketServer.send(oldConn, json: [
                                "serverContent": [
                                    "inputTranscription": ["text": "旧句。"],
                                    "outputTranscription": ["text": "Old tail."],
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                                ],
                            ])
                            for _ in 0..<10 {
                                LoopbackWebSocketServer.send(oldConn, json: [
                                    "serverContent": [
                                        "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                    ],
                                ])
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
                                LoopbackWebSocketServer.close(oldConn, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                            }
                        }
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "qr-\(index)"]])
                    }
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                    }
                } else if index == 2 {
                    let count = conn2AudioFrames.withLock { c -> Int in c += 1; return c }
                    if count == 1 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "恢复了。"],
                                "outputTranscription": ["text": "Recovered cleanly."],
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

        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 1, translationVolume: 1, ducksOriginal: true)
        defer { player.stop() }
        let playbackPath = TranslationPlaybackPath()
        playbackPath.install(player)
        defer { playbackPath.stop() }

        let translations = LockedBox<[String]>([])
        let failures = LockedBox<[String]>([])
        let streamStarts = LockedBox(0)
        let batcher = TranslationEventBatcher(
            label: "test.quota.handover",
            deliver: { _ in },
            deliverAudio: { data in playbackPath.enqueue(data) },
            audioEvent: { event in playbackPath.audioEvent(event) }
        )

        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-overlap-quota"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .streamStarted: streamStarts.withLock { $0 += 1 }
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .failed(let m): failures.withLock { $0.append(m) }
            default: break
            }
            batcher.submit(event)
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(client, frame: loud) { conn1Rejected.current })
        #expect(await waitUntil(timeout: .seconds(5)) { translations.current == ["Old tail."] })
        client.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) {
            translations.current == ["Old tail.", "Recovered cleanly."]
        })
        // Recovery must NOT emit a second `.streamStarted` that flushes old audio in the player.
        #expect(streamStarts.current == 1)
        #expect(player.queuedTranslationSeconds >= 0.45)
        #expect(failures.current.isEmpty)
        #expect(!client.isFailed)
    }

    /// Fails if a transient disconnect on the replacement connection mid-audio drops
    /// buffered `held` output, flushes already-received valid PCM via `.responseFinished("interrupted")`,
    /// or emits `.streamStarted` on recovery.
    @MainActor
    @Test func forcedGoAwayReplacementTransientDropPreservesHeldOutputAndRecovers() async throws {
        let speechPCM = makePCM(sampleCount: 12_000, amplitude: 8_000) // 0.5 s at 24 kHz
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let conn1AudioSeen = LockedBox(false)
        let conn1Dropped = LockedBox(false)
        let conn2Ready = LockedBox(false)

        let server = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "td-\(index)"]])
                    if index == 2 { conn2Ready.withLock { $0 = true } }
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                    }
                } else if index == 1 {
                    let first = conn1AudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    guard first else { return }
                    // Deliver conn 1's output MID-AUDIO (no trailing silence!) into `held`, then drop with WS 1011.
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "新句暂存。"],
                            "outputTranscription": ["text": "New held."],
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                        ],
                    ])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError), reason: "Transient drop")
                        conn1Dropped.withLock { $0 = true }
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
                            guard let oldConn = oldConnBox.current else { return }
                            LoopbackWebSocketServer.send(oldConn, json: [
                                "serverContent": [
                                    "inputTranscription": ["text": "旧句。"],
                                    "outputTranscription": ["text": "Old tail."],
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                                ],
                            ])
                            for _ in 0..<10 {
                                LoopbackWebSocketServer.send(oldConn, json: [
                                    "serverContent": [
                                        "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                    ],
                                ])
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
                                LoopbackWebSocketServer.close(oldConn, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                            }
                        }
                    }
                }
            }
        }
        defer { server.stop() }

        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 1, translationVolume: 1, ducksOriginal: true)
        defer { player.stop() }
        let playbackPath = TranslationPlaybackPath()
        playbackPath.install(player)
        defer { playbackPath.stop() }

        let translations = LockedBox<[String]>([])
        let streamStarts = LockedBox(0)
        let failures = LockedBox<[String]>([])
        let audioFinishedStatuses = LockedBox<[String]>([])
        let batcher = TranslationEventBatcher(
            label: "test.held.drop",
            deliver: { _ in },
            deliverAudio: { data in playbackPath.enqueue(data) },
            audioEvent: { event in playbackPath.audioEvent(event) }
        )

        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-held-drop"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .streamStarted: streamStarts.withLock { $0 += 1 }
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .responseFinished(let status):
                if case .identified(let id, _) = event, id.responseID != nil {
                    audioFinishedStatuses.withLock { $0.append(status) }
                }
            case .failed(let m): failures.withLock { $0.append(m) }
            default: break
            }
            batcher.submit(event)
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(client, frame: loud) { conn1Dropped.current })
        #expect(await waitUntil(timeout: .seconds(5)) {
            translations.current == ["Old tail.", "New held."] && conn2Ready.current
        })
        // Both audio responses (old + mid-audio dropped replacement) must close as "completed"
        // so `ResponseAudioRouter` keeps both PCM segments queued instead of calling `player.flush()`.
        #expect(audioFinishedStatuses.current == ["completed", "completed"])
        #expect(await waitUntil(timeout: .seconds(2)) { player.queuedTranslationSeconds >= 1.0 })
        #expect(streamStarts.current == 1)
        #expect(failures.current.isEmpty)
    }

    /// Fails if `finishLive()` during a forced handover exceeds `liveFinishTimeout`
    /// because parallel silence frames were not counted, or if a previous handover's
    /// activity leaks into a later normal `finishLive()` and cuts off a delayed reply.
    @Test func finishLiveDuringForcedHandoverRespectsBudgetAndIsolatesLaterFinish() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let conn1AudioSeen = LockedBox(false)
        let conn1ReplySent = LockedBox(false)

        let server = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "fh-\(index)"]])
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                    }
                } else if index == 1 {
                    let first = conn1AudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        // Hold conn 0 draining for 0.5 s so parallel silence ticks must count toward budget.
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) {
                            guard let oldConn = oldConnBox.current else { return }
                            LoopbackWebSocketServer.send(oldConn, json: [
                                "serverContent": [
                                    "inputTranscription": ["text": "第一句。"],
                                    "outputTranscription": ["text": "First tail."],
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                                ],
                            ])
                            for _ in 0..<10 {
                                LoopbackWebSocketServer.send(oldConn, json: [
                                    "serverContent": [
                                        "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                    ],
                                ])
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                                LoopbackWebSocketServer.close(oldConn, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                            }
                        }
                    } else {
                        let sendOnce = conn1ReplySent.withLock { sent -> Bool in
                            if sent { return false }; sent = true; return true
                        }
                        if sendOnce {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": [
                                    "inputTranscription": ["text": "最后一句。"],
                                    "outputTranscription": ["text": "Final words."],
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
        }
        defer { server.stop() }

        let translations = LockedBox<[String]>([])
        let terminal = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0,
                finishDrainMaxSeconds: 2.0
            ),
            diagnosticLabel: "test-finish-handover"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(client, frame: loud) { conn1AudioSeen.current })

        let startFinish = ContinuousClock.now
        await client.finishLive()
        let elapsed = ContinuousClock.now - startFinish
        #expect(elapsed < client.liveFinishTimeout)
        #expect(translations.current == ["First tail.", "Final words."])
        #expect(terminal.current == ["finished"])
    }

    /// Fails if a repeated shorter GoAway received on an already-draining old socket
    /// is ignored instead of tightening `DrainingHandover.deadline`.
    @Test func drainingOldConnectionTightensDeadlineOnRepeatedGoAway() async throws {
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let conn1AudioSeen = LockedBox(false)

        let server = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "tg-\(index)"]])
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        // 5 s GoAway immediately forces cutover with a ~4.5 s drain deadline.
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "5s"]])
                    }
                } else if index == 1 {
                    let first = conn1AudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "新句。"],
                            "outputTranscription": ["text": "Released early."],
                        ],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                            ],
                        ])
                    }
                    // Tighten conn 0's remaining lifetime to 0.15 s while it is already draining.
                    if let oldConn = oldConnBox.current {
                        LoopbackWebSocketServer.send(oldConn, json: ["goAway": ["timeLeft": "0.15s"]])
                    }
                }
            }
        }
        defer { server.stop() }

        let translations = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-tighten-drain"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .translationComplete(let t) = event.payload {
                translations.withLock { $0.append(t) }
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(client, frame: loud) { conn1AudioSeen.current })
        let tightenedAt = ContinuousClock.now
        #expect(await waitUntil(timeout: .seconds(3)) { translations.current == ["Released early."] })
        #expect(ContinuousClock.now - tightenedAt < .seconds(2.5))
    }

    /// Fails if stopping after a quota-rejected replacement (with zero buffered audio)
    /// reports a spurious disconnect error, or if post-handover `finishLive()` cuts off
    /// a delayed turn at 1.5 s due to leaked handover activity state.
    @Test func quotaStopWithNoPendingAudioAndPostHandoverFinishStayAccurate() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let conn1Rejected = LockedBox(false)

        // Part 1: Quota rejection during handover + finishLive() with zero pending audio.
        let quotaServer = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        conn1Rejected.withLock { $0 = true }
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "qs-\(index)"]])
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                    }
                }
            }
        }
        defer { quotaServer.stop() }

        let quotaTerminal = LockedBox<[String]>([])
        let quotaClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: quotaServer.url,
                goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-quota-stop"
        )
        defer { quotaClient.close() }
        quotaClient.onEvent = { event in
            switch event.payload {
            case .finished: quotaTerminal.withLock { $0.append("finished") }
            case .failed(let m): quotaTerminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        quotaClient.connect()
        #expect(await quotaClient.waitUntilReady(timeout: 5))
        quotaClient.sendAudio(makePCM(sampleCount: 640, amplitude: 8_000))
        #expect(await waitUntil(timeout: .seconds(5)) { conn1Rejected.current })
        if let oldConn = oldConnBox.current {
            LoopbackWebSocketServer.send(oldConn, json: [
                "serverContent": [
                    "inputTranscription": ["text": "收尾。"],
                    "outputTranscription": ["text": "Clean stop."],
                ],
            ])
            for _ in 0..<10 {
                LoopbackWebSocketServer.send(oldConn, json: [
                    "serverContent": [
                        "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                    ],
                ])
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
                LoopbackWebSocketServer.close(oldConn, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
            }
        }
        await quotaClient.finishLive()
        #expect(quotaTerminal.current == ["finished"])

        // Part 2: Post-handover normal turn with 1.8 s delayed reply must not exit early at 1.5 s.
        let postOldConn = LockedBox<NWConnection?>(nil)
        let postOldAudio = LockedBox(false)
        let conn1FirstSeen = LockedBox(false)
        let allowSecondTurn = LockedBox(false)
        let secondTurnArmed = LockedBox(false)
        let postServer = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { postOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "ph-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = postOldAudio.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                    }
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    let first = conn1FirstSeen.withLock { seen -> Bool in
                        if seen { return false }; seen = true; return true
                    }
                    if first {
                        // Reply into `held` during handover, then close old conn so handover completes.
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "交接句。"],
                                "outputTranscription": ["text": "Handover held."],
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
                        if let old = postOldConn.current {
                            LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                        }
                    } else if allowSecondTurn.current {
                        let arm = secondTurnArmed.withLock { armed -> Bool in
                            if armed { return false }; armed = true; return true
                        }
                        if arm {
                            // Second turn on conn 1 replies after 1.8 s (past 1.5 s if handover activity leaked).
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1_800)) {
                                LoopbackWebSocketServer.send(conn, json: [
                                    "serverContent": [
                                        "inputTranscription": ["text": "最后迟到。"],
                                        "outputTranscription": ["text": "Late last turn."],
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
            }
        }
        defer { postServer.stop() }

        let postTranslations = LockedBox<[String]>([])
        let postClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: postServer.url,
                goAwayQuietInputWindow: 5.0,
                finishDrainMaxSeconds: 3.0
            ),
            diagnosticLabel: "test-post-handover"
        )
        defer { postClient.close() }
        postClient.onEvent = { event in
            if case .translationComplete(let t) = event.payload {
                postTranslations.withLock { $0.append(t) }
            }
        }
        postClient.connect()
        #expect(await postClient.waitUntilReady(timeout: 5))
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(postClient, frame: loud) { conn1FirstSeen.current })
        #expect(await waitUntil(timeout: .seconds(5)) { postTranslations.current == ["Handover held."] })
        // Send second turn on conn 1 and immediately stop.
        allowSecondTurn.withLock { $0 = true }
        postClient.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(3)) { secondTurnArmed.current })
        await postClient.finishLive()
        #expect(postTranslations.current == ["Handover held.", "Late last turn."])
    }

    /// Fails if a quota-stalled old drain holds onto the concurrent slot past the 5 s
    /// replay buffer budget while the user keeps speaking, discarding buffered speech.
    @Test func forcedGoAwayQuotaStallReleasesOldBeforeBufferOverflow() async throws {
        let oldAudioSeen = LockedBox(false)
        let conn1Rejected = LockedBox(false)
        let conn2Frames = LockedBox(0)

        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        conn1Rejected.withLock { $0 = true }
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "bp-\(index)"]])
                    }
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let first = oldAudioSeen.withLock { was -> Bool in
                        if was { return false }; was = true; return true
                    }
                    if first {
                        // Long 10 s GoAway drain would overflow the 5 s replay buffer unless
                        // buffer-pressure releases conn 0 early.
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "10s"]])
                    }
                } else if index == 2 {
                    conn2Frames.withLock { $0 += 1 }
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
                goAwayQuietInputWindow: 5.0,
                finishDrainMaxSeconds: 6.0
            ),
            diagnosticLabel: "test-quota-buffer"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        // Trigger forced cutover + quota rejection on conn 1.
        let frame = makePCM(sampleCount: 640, amplitude: 8_000) // 40 ms = 1,280 bytes
        client.sendAudio(frame)
        #expect(await waitUntil(timeout: .seconds(5)) { conn1Rejected.current })

        // Feed 130 frames (166,400 bytes > 160,000 byte budget) in bursts (~0.26 s) while conn 0 has a 9 s drain deadline.
        for batch in 0..<13 {
            for _ in 0..<10 { client.sendAudio(frame) }
            if batch < 12 { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(await waitUntil(timeout: .seconds(6)) { conn2Frames.current == 130 })
        let bufferLogs = LogStore.shared.snapshot()
            .map(\.message)
            .filter { $0.contains("[test-quota-buffer]") }
        #expect(bufferLogs.contains { $0.contains("reason=replay buffer pressure") })
        #expect(!bufferLogs.contains { $0.contains("replay buffer discarded") })
    }

    /// Fails if replaying pre-finish `held` output pollutes `FinishState.sawActivity`
    /// and cuts off a second sentence spoken before handover completed.
    @Test func forcedGoAwayPreFinishHeldDoesNotCutOffSecondTurnOnStop() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldConnBox = LockedBox<NWConnection?>(nil)
        let oldAudioSeen = LockedBox(false)
        let conn1FirstHeld = LockedBox(false)
        let allowSecond = LockedBox(false)
        let secondSeen = LockedBox(false)

        let server = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { oldConnBox.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "pf-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = oldAudioSeen.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4s"]])
                    }
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    let first = conn1FirstHeld.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first {
                        // First sentence arrives into `held` BEFORE finishLive() is called.
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "第一句。"],
                                "outputTranscription": ["text": "First."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        // Hold the final silence frame until after old conn closes so `segments.isActive`
                        // is still true on replay (proving `outputActive` alone never sets `sawActivity`).
                        for _ in 0..<9 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": [
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                ],
                            ])
                        }
                    } else if allowSecond.current {
                        let arm = secondSeen.withLock { s -> Bool in if s { return false }; s = true; return true }
                        if arm {
                            // Old conn finishes its own utterance cleanly at 60 ms and closes at 100 ms,
                            // sentence 1's final silence arrives at 200 ms, and "Second." arrives at 1.9 s.
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
                                guard let old = oldConnBox.current else { return }
                                LoopbackWebSocketServer.send(old, json: [
                                    "serverContent": ["inputTranscription": ["text": "零。"], "outputTranscription": ["text": "Zero."]],
                                ])
                                for _ in 0..<10 {
                                    LoopbackWebSocketServer.send(old, json: [
                                        "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                                    ])
                                }
                                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                                    LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                                }
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                                LoopbackWebSocketServer.send(conn, json: [
                                    "serverContent": [
                                        "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]],
                                    ],
                                ])
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1_900)) {
                                LoopbackWebSocketServer.send(conn, json: [
                                    "serverContent": [
                                        "inputTranscription": ["text": "第二句。"],
                                        "outputTranscription": ["text": "Second."],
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
            }
        }
        defer { server.stop() }

        let translations = LockedBox<[String]>([])
        let terminal = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0,
                finishDrainMaxSeconds: 3.5
            ),
            diagnosticLabel: "test-prefinish-held"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        #expect(try await sendUntil(client, frame: loud) { conn1FirstHeld.current })
        try await Task.sleep(for: .milliseconds(60))
        allowSecond.withLock { $0 = true }
        client.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(3)) { secondSeen.current })
        await client.finishLive()
        #expect(translations.current == ["Zero.", "First.", "Second."])
        #expect(terminal.current == ["finished"])
    }

    /// Fails if stopping during a quota-stalled handover with a small buffered tail lets
    /// the old drain eat the entire finish budget and silently drops the tail, including
    /// a tail spoken below the activity level.
    @Test(arguments: [Int16(8_000), 200])
    func forcedGoAwayQuotaStopWithSmallTailReservesBudgetAndDeliversReply(tailAmplitude: Int16) async throws {
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let oldAudioSeen = LockedBox(false)
        let conn1Rejected = LockedBox(false)
        let conn2Replied = LockedBox(false)

        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        conn1Rejected.withLock { $0 = true }
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "qst-\(index)"]])
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = oldAudioSeen.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["inputTranscription": ["text": "前。"], "outputTranscription": ["text": "Before."]],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "3.0s"]])
                    }
                } else if index == 2, text.contains("\"realtimeInput\"") {
                    let first = conn2Replied.withLock { s -> Bool in if s { return false }; s = true; return true }
                    guard first else { return }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(450)) {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "谢谢。"],
                                "outputTranscription": ["text": "Thanks."],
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

        let translations = LockedBox<[String]>([])
        let terminal = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                goAwayQuietInputWindow: 5.0,
                finishDrainMaxSeconds: 2.5
            ),
            diagnosticLabel: "test-quota-small-tail"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t):
                if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        // Trigger forced handover; old conn answers cleanly before quota rejection arrives AFTER finishLive() begins.
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        client.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) { conn1Rejected.current })
        // Small 160 ms tail (< 112 KB pressure threshold) buffered before user clicks Stop.
        let tail = makePCM(sampleCount: 640, amplitude: tailAmplitude)
        for _ in 0..<4 { client.sendAudio(tail) }

        let started = ContinuousClock.now
        await client.finishLive()
        #expect(ContinuousClock.now - started < client.liveFinishTimeout)
        #expect(translations.current == ["Before.", "Thanks."])
        #expect(terminal.current == ["finished"])
    }

    /// Verifies three handover resilience invariants:
    /// 1. Replacement retry exhaustion still lets the old socket drain and delivers `held` before `.failed`.
    /// 2. A post-drain second concurrent-quota rejection retries with backoff instead of failing fatally.
    /// 3. During handover ADC auth refresh, old-socket output does not reset `authRetryAttempted`.
    @Test func forcedGoAwayRetryExhaustionPostDrainQuotaAndHandoverADCStayCorrect() async throws {
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)

        // 1. Replacement retry exhaustion must still deliver old + held before failing.
        let exhaustOldConn = LockedBox<NWConnection?>(nil)
        let exhaustOldAudio = LockedBox(false)
        let conn1SentHeld = LockedBox(false)
        let exhaustServer = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { exhaustOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 0 || index == 1 {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "ex-\(index)"]])
                    } else {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError), reason: "Still down")
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = exhaustOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]])
                    }
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    let first = conn1SentHeld.withLock { s -> Bool in if s { return false }; s = true; return true }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": ["inputTranscription": ["text": "新。"], "outputTranscription": ["text": "Held before fail."]],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError), reason: "Drop 1")
                    }
                    // Old conn finishes AFTER conn 2..4 exhaust earlyRetryLimit (> 1.75 s total backoff).
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(2_200)) {
                        guard let old = exhaustOldConn.current else { return }
                        LoopbackWebSocketServer.send(old, json: [
                            "serverContent": ["inputTranscription": ["text": "旧。"], "outputTranscription": ["text": "Old before fail."]],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(old, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                            LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                        }
                    }
                }
            }
        }
        defer { exhaustServer.stop() }

        let exhaustEvents = LockedBox<[String]>([])
        let exhaustClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: exhaustServer.url, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-exhaust-handover"
        )
        defer { exhaustClient.close() }
        exhaustClient.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t): exhaustEvents.withLock { $0.append("t:\(t)") }
            case .failed: exhaustEvents.withLock { $0.append("failed") }
            default: break
            }
        }
        exhaustClient.connect()
        #expect(await exhaustClient.waitUntilReady(timeout: 5))
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        for _ in 0..<15 {
            exhaustClient.sendAudio(loud)
            try await Task.sleep(for: .milliseconds(30))
            if conn1SentHeld.current { break }
        }
        #expect(await waitUntil(timeout: .seconds(6)) { exhaustEvents.current.contains("failed") })
        #expect(exhaustEvents.current == ["t:Old before fail.", "t:Held before fail.", "failed"])

        // 2. Post-drain second concurrent-quota rejection retries with backoff cleanly.
        let qOldConn = LockedBox<NWConnection?>(nil)
        let qOldAudio = LockedBox(false)
        let qConn3Audio = LockedBox(false)
        let qServer = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { qOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
                            if let old = qOldConn.current {
                                LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                            }
                        }
                    } else if index == 2 {
                        // Second quota rejection right after old conn closed (lagging server slot release).
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "q2-\(index)"]])
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = qOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first { LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]]) }
                } else if index == 3, text.contains("\"realtimeInput\"") {
                    let first = qConn3Audio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": ["inputTranscription": ["text": "重连成功。"], "outputTranscription": ["text": "Recovered after 2nd quota."]],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                }
            }
        }
        defer { qServer.stop() }

        let qTranslations = LockedBox<[String]>([])
        let qStreamStarts = LockedBox(0)
        let qFailures = LockedBox<[String]>([])
        let qClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: qServer.url, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-second-quota"
        )
        defer { qClient.close() }
        qClient.onEvent = { event in
            switch event.payload {
            case .streamStarted: qStreamStarts.withLock { $0 += 1 }
            case .translationComplete(let t): qTranslations.withLock { $0.append(t) }
            case .failed(let m): qFailures.withLock { $0.append(m) }
            default: break
            }
        }
        qClient.connect()
        #expect(await qClient.waitUntilReady(timeout: 5))
        qClient.sendAudio(loud)
        try await Task.sleep(for: .milliseconds(150))
        qClient.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) { qTranslations.current == ["Recovered after 2nd quota."] })
        #expect(qStreamStarts.current == 1)
        #expect(qFailures.current.isEmpty)

        // 3. Handover ADC auth refresh: old-socket output must NOT reset `authRetryAttempted`.
        let adcFile = try writeTempFile("""
        {"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r","quota_project_id":"test-project"}
        """)
        defer { try? FileManager.default.removeItem(at: adcFile.deletingLastPathComponent()) }
        let oauthEndpoint = URL(string: "https://oauth.test/handover-adc-\(UUID().uuidString)")!
        defer { MockOAuthURLProtocol.unregister(oauthEndpoint) }
        let tokenFetches = LockedBox(0)
        MockOAuthURLProtocol.register(oauthEndpoint) { request in
            let n = tokenFetches.withLock { c -> Int in c += 1; return c }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"access_token":"ya29.token-\#(n)","expires_in":3600}"#.utf8))
        }
        let adcAuth = GoogleADCAuth(
            adcFilePath: adcFile.path,
            projectOverride: "test-project",
            tokenEndpoint: oauthEndpoint,
            session: makeMockSession()
        )
        let adcOldConn = LockedBox<NWConnection?>(nil)
        let adcOldAudio = LockedBox(false)
        let adcServer = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { adcOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 0 {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "adc-0"]])
                    } else if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Invalid authentication token")
                        // Old socket emits real content right after conn 1's auth failure.
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                            guard let old = adcOldConn.current else { return }
                            LoopbackWebSocketServer.send(old, json: [
                                "serverContent": ["inputTranscription": ["text": "旧话。"], "outputTranscription": ["text": "Old during auth."]],
                            ])
                            for _ in 0..<10 {
                                LoopbackWebSocketServer.send(old, json: [
                                    "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                                ])
                            }
                        }
                    } else {
                        // Refreshed token also rejected; must fail fast (2 total fetches, never 3).
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
                            LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Invalid authentication token")
                        }
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = adcOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first { LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "3s"]]) }
                }
            }
        }
        defer { adcServer.stop() }

        let adcEvents = LockedBox<[String]>([])
        let adcClient = GeminiTranslationClient(
            config: .init(
                auth: .vertexADC(projectOverride: "test-project"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: adcServer.url, adcAuthOverride: adcAuth, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-handover-adc"
        )
        defer { adcClient.close() }
        adcClient.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t): adcEvents.withLock { $0.append("t:\(t)") }
            case .failed: adcEvents.withLock { $0.append("failed") }
            default: break
            }
        }
        adcClient.connect()
        #expect(await adcClient.waitUntilReady(timeout: 5))
        adcClient.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) { adcEvents.current.contains("failed") })
        #expect(adcEvents.current == ["t:Old during auth.", "failed"])
        #expect(tokenFetches.current == 2)
    }

    /// Fails if stopping during handover inverts success/failure:
    /// - Replacement dropped AFTER receiving speech (even on quota) must report `.failed`.
    /// - Replacement dropped transiently BEFORE receiving any audio must report `.finished`
    ///   once the old socket drains cleanly with zero buffered speech.
    @Test func forcedGoAwayStopReportsUnsettledDropVsCleanIdleDropAccurately() async throws {
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)

        // Half A: conn 1 receives speech, then closes with quota -> finishLive() MUST fail.
        let aOldConn = LockedBox<NWConnection?>(nil)
        let aOldAudio = LockedBox(false)
        let aConn1Dropped = LockedBox(false)
        let serverA = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { aOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sa-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = aOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first { LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]]) }
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded")
                    aConn1Dropped.withLock { $0 = true }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
                        if let old = aOldConn.current {
                            LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
                        }
                    }
                }
            }
        }
        defer { serverA.stop() }

        let terminalA = LockedBox<[String]>([])
        let clientA = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: serverA.url, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-stop-unsettled"
        )
        defer { clientA.close() }
        clientA.onEvent = { event in
            switch event.payload {
            case .finished: terminalA.withLock { $0.append("finished") }
            case .failed: terminalA.withLock { $0.append("failed") }
            default: break
            }
        }
        clientA.connect()
        #expect(await clientA.waitUntilReady(timeout: 5))
        #expect(try await sendUntil(clientA, frame: loud) { aConn1Dropped.current })
        await clientA.finishLive()
        #expect(terminalA.current == ["failed"])

        // Half B: conn 1 fails transiently BEFORE setup (0 input received), old settles cleanly -> finishLive() MUST succeed.
        let bSilencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let bOldConn = LockedBox<NWConnection?>(nil)
        let bOldAudio = LockedBox(false)
        let bConn1Dropped = LockedBox(false)
        let serverB = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { bOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 0 {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sb-0"]])
                    } else {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError), reason: "Transient drop")
                        bConn1Dropped.withLock { $0 = true }
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = bOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first { LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]]) }
                }
            }
        }
        defer { serverB.stop() }

        let terminalB = LockedBox<[String]>([])
        let clientB = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: serverB.url, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-stop-idle-drop"
        )
        defer { clientB.close() }
        clientB.onEvent = { event in
            switch event.payload {
            case .finished: terminalB.withLock { $0.append("finished") }
            case .failed: terminalB.withLock { $0.append("failed") }
            default: break
            }
        }
        clientB.connect()
        #expect(await clientB.waitUntilReady(timeout: 5))
        clientB.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) { bConn1Dropped.current })
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
            guard let old = bOldConn.current else { return }
            LoopbackWebSocketServer.send(old, json: [
                "serverContent": ["inputTranscription": ["text": "旧句。"], "outputTranscription": ["text": "Old settled."]],
            ])
            for _ in 0..<10 {
                LoopbackWebSocketServer.send(old, json: [
                    "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": bSilencePCM.base64EncodedString()]]]]],
                ])
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
            }
        }
        await clientB.finishLive()
        #expect(terminalB.current == ["finished"])

        // Half C: old socket closes with unsettled speech (zero translation) during finishLive -> MUST fail.
        let cOldConn = LockedBox<NWConnection?>(nil)
        let cOldAudio = LockedBox(false)
        let cConn1Ready = LockedBox(false)
        let serverC = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { cOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sc-\(index)"]])
                    if index == 1 { cConn1Ready.withLock { $0 = true } }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = cOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first { LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "4.0s"]]) }
                }
            }
        }
        defer { serverC.stop() }

        let terminalC = LockedBox<[String]>([])
        let clientC = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: serverC.url, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-stop-old-unsettled"
        )
        defer { clientC.close() }
        clientC.onEvent = { event in
            switch event.payload {
            case .finished: terminalC.withLock { $0.append("finished") }
            case .failed: terminalC.withLock { $0.append("failed") }
            default: break
            }
        }
        clientC.connect()
        #expect(await clientC.waitUntilReady(timeout: 5))
        clientC.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) { cConn1Ready.current })
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
            if let old = cOldConn.current {
                LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
            }
        }
        await clientC.finishLive()
        #expect(terminalC.current == ["failed"])

        // Half D: conn 1 receives speech, drops transiently, and idle conn 2 opens before old closes -> MUST still fail.
        let dOldConn = LockedBox<NWConnection?>(nil)
        let dOldAudio = LockedBox(false)
        let dConn2Ready = LockedBox(false)
        let serverD = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { dOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sd-\(index)"]])
                    if index == 2 { dConn2Ready.withLock { $0 = true } }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = dOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first { LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "2.0s"]]) }
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError), reason: "Transient drop")
                }
            }
        }
        defer { serverD.stop() }

        let terminalD = LockedBox<[String]>([])
        let clientD = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: serverD.url, goAwayQuietInputWindow: 5.0
            ),
            diagnosticLabel: "test-stop-reconnected-loss"
        )
        defer { clientD.close() }
        clientD.onEvent = { event in
            switch event.payload {
            case .finished: terminalD.withLock { $0.append("finished") }
            case .failed: terminalD.withLock { $0.append("failed") }
            default: break
            }
        }
        clientD.connect()
        #expect(await clientD.waitUntilReady(timeout: 5))
        for _ in 0..<20 {
            clientD.sendAudio(loud)
            try await Task.sleep(for: .milliseconds(30))
            if dConn2Ready.current { break }
        }
        #expect(dConn2Ready.current)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(60)) {
            if let old = dOldConn.current {
                LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
            }
        }
        await clientD.finishLive()
        #expect(terminalD.current == ["failed"])
    }

    /// Guards three main-path regressions:
    /// 1. Transient failure during an idle GoAway rotation enters dormancy instead of failing the call.
    /// 2. Pure silence buffered during a quota-stalled handover never steals old-drain budget on Stop.
    /// 3. Stopping immediately after a translation completes exits fast instead of waiting 7 s.
    @Test func idleRotationDormancyPureSilenceQuotaStopAndFastNormalFinishStayHealthy() async throws {
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)

        // 1. Idle GoAway rotation hitting transient failure enters dormancy and resumes on next speech.
        let idleConn1Failed = LockedBox(false)
        let idleConn2Audio = LockedBox(false)
        let idleServer = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.internalServerError), reason: "Transient")
                        idleConn1Failed.withLock { $0 = true }
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "id-\(index)"]])
                        if index == 0 {
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(160)) {
                                LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "30s"]])
                            }
                        }
                    }
                } else if index == 2, text.contains("\"realtimeInput\"") {
                    idleConn2Audio.withLock { $0 = true }
                }
            }
        }
        defer { idleServer.stop() }

        let idleFailures = LockedBox<[String]>([])
        let idleClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: idleServer.url, goAwayQuietInputWindow: 0.05, dormantAfter: 0.1
            ),
            diagnosticLabel: "test-idle-rot-dormant"
        )
        defer { idleClient.close() }
        idleClient.onEvent = { event in
            if case .failed(let m) = event.payload { idleFailures.withLock { $0.append(m) } }
        }
        idleClient.connect()
        #expect(await idleClient.waitUntilReady(timeout: 5))
        #expect(await waitUntil(timeout: .seconds(4)) { idleConn1Failed.current })
        try await Task.sleep(for: .milliseconds(200))
        #expect(idleFailures.current.isEmpty)
        #expect(!idleClient.isFailed)
        idleClient.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) { idleConn2Audio.current })

        // 2. Pure digital silence buffered after quota rejection must not steal old drain budget on Stop.
        let qOldConn = LockedBox<NWConnection?>(nil)
        let qOldAudio = LockedBox(false)
        let qConn1Rejected = LockedBox(false)
        let qServer = try await LoopbackWebSocketServer { index, conn in
            if index == 0 { qOldConn.withLock { $0 = conn } }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 1 {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        qConn1Rejected.withLock { $0 = true }
                    } else {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "ps-\(index)"]])
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let first = qOldAudio.withLock { s -> Bool in if s { return false }; s = true; return true }
                    if first {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "3.0s"]])
                    }
                }
            }
        }
        defer { qServer.stop() }

        let qTranslations = LockedBox<[String]>([])
        let qTerminal = LockedBox<[String]>([])
        let qClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: qServer.url, goAwayQuietInputWindow: 5.0, finishDrainMaxSeconds: 2.6
            ),
            diagnosticLabel: "test-pure-silence-quota"
        )
        defer { qClient.close() }
        qClient.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t): if !t.isEmpty { qTranslations.withLock { $0.append(t) } }
            case .finished: qTerminal.withLock { $0.append("finished") }
            case .failed(let m): qTerminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
        }
        qClient.connect()
        #expect(await qClient.waitUntilReady(timeout: 5))
        qClient.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) { qConn1Rejected.current })
        // Upload 320 ms of pure digital silence (as SilenceGate does during hangover) before Stop.
        for _ in 0..<8 { qClient.sendAudio(Data(count: 1_280)) }
        // Old reply arrives at 1.6 s (> 1.4 s if reserveQuotaFinishBudget wrongly cut off old conn).
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1_600)) {
            guard let old = qOldConn.current else { return }
            LoopbackWebSocketServer.send(old, json: [
                "serverContent": ["inputTranscription": ["text": "再见。"], "outputTranscription": ["text": "Goodbye."]],
            ])
            for _ in 0..<10 {
                LoopbackWebSocketServer.send(old, json: [
                    "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                ])
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                LoopbackWebSocketServer.close(old, code: .protocolCode(.policyViolation), reason: "Session time limit exceeded")
            }
        }
        await qClient.finishLive()
        #expect(qTranslations.current == ["Goodbye."])
        #expect(qTerminal.current == ["finished"])

        // 3. Normal Stop right after a translation arrives settles fast instead of waiting full finishDrainMaxSeconds.
        let fReplied = LockedBox(false)
        let fServer = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "fs-0"]])
                } else if text.contains("\"realtimeInput\"") {
                    let first = fReplied.withLock { s -> Bool in if s { return false }; s = true; return true }
                    guard first else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": ["inputTranscription": ["text": "好了。"], "outputTranscription": ["text": "Done."]],
                    ])
                    // Only 9 silence frames so `segments.isActive` is still true when Stop starts; 10th arrives on drain.
                    for _ in 0..<9 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                }
            }
        }
        defer { fServer.stop() }

        let fDone = LockedBox(false)
        let fClient = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"), sourceLanguage: "zh", targetLanguage: "en",
                wantsAudio: true, customURL: fServer.url, finishDrainMaxSeconds: 5.0
            ),
            diagnosticLabel: "test-fast-normal-stop"
        )
        defer { fClient.close() }
        fClient.onEvent = { event in
            if case .translationComplete("Done.") = event.payload { fDone.withLock { $0 = true } }
        }
        fClient.connect()
        #expect(await fClient.waitUntilReady(timeout: 5))
        fClient.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(3)) { fDone.current })
        let beforeStop = ContinuousClock.now
        await fClient.finishLive()
        #expect(ContinuousClock.now - beforeStop < .seconds(3.0))
    }

    // MARK: - Idle Session Reset (Issue #1)

    /// Fails if a translating audio session fails to reset once after sustained quiet
    /// (including when `SilenceGate` stops uploading before 2.5 s of output silence),
    /// loops resets during prolonged silence across `sweep()` ticks, flushes queued
    /// playback via a second `.streamStarted`, or burns 7 s draining an idle reset socket.
    @MainActor
    @Test func idleResetReplacesSessionOnceAfterVoiceOutputAndPreservesPlaybackAndFastFinish() async throws {
        let speechPCM = makePCM(sampleCount: 12_000, amplitude: 8_000) // 0.5 s at 24 kHz
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)

        let connCount = LockedBox(0)
        let conn0Audio = LockedBox(0)
        let conn1Audio = LockedBox(0)
        let conn2Audio = LockedBox(0)

        let server = try await LoopbackWebSocketServer { index, conn in
            connCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "ir-\(index)"]])
                    if index == 1 {
                        // Stream silence PCM onto fresh conn 1 to verify removing `hasProducedVoice`
                        // would trigger repeated resets across short sweep ticks.
                        for i in 1...4 {
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(i * 60)) {
                                LoopbackWebSocketServer.send(conn, json: [
                                    "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                                ])
                            }
                        }
                    }
                    return
                }
                guard text.contains("\"realtimeInput\"") else { return }
                if index == 0 {
                    let n = conn0Audio.withLock { c -> Int in c += 1; return c }
                    guard n == 1 else { return }
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "第一轮。"],
                            "outputTranscription": ["text": "Turn one."],
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                        ],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                } else if index == 1 {
                    let n = conn1Audio.withLock { c -> Int in c += 1; return c }
                    guard n == 1 else { return }
                    // Send only 4 silence frames (1.0 s < 2.5 s) simulating a slow reply whose
                    // `SilenceGate` paused upload before `segments.isActive` cleared.
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "第二轮。"],
                            "outputTranscription": ["text": "Turn two."],
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                        ],
                    ])
                    for _ in 0..<4 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                } else if index == 2 {
                    conn2Audio.withLock { $0 += 1 }
                }
            }
        }
        defer { server.stop() }

        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 1, translationVolume: 1, ducksOriginal: true)
        defer { player.stop() }
        let playbackPath = TranslationPlaybackPath()
        playbackPath.install(player)
        defer { playbackPath.stop() }

        let streamStarts = LockedBox(0)
        let readyCount = LockedBox(0)
        let translations = LockedBox<[String]>([])
        let terminal = LockedBox<[String]>([])
        let batcher = TranslationEventBatcher(
            label: "test.idle.reset",
            deliver: { _ in },
            deliverAudio: { data in playbackPath.enqueue(data) },
            audioEvent: { event in playbackPath.audioEvent(event) }
        )

        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                sweepInterval: 0.05,
                idleResetQuietWindow: 0.25
            ),
            diagnosticLabel: "test-idle-reset"
        )
        defer { client.close() }
        client.onEvent = { event in
            switch event.payload {
            case .streamStarted: streamStarts.withLock { $0 += 1 }
            case .sessionReady: readyCount.withLock { $0 += 1 }
            case .translationComplete(let t): if !t.isEmpty { translations.withLock { $0.append(t) } }
            case .finished: terminal.withLock { $0.append("finished") }
            case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
            default: break
            }
            batcher.submit(event)
        }

        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))

        // Turn 1 produces voice on conn 0; after 0.25 s quiet, client swaps cleanly to conn 1.
        client.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) {
            translations.current == ["Turn one."] && readyCount.current == 2
        })
        #expect(connCount.current == 2)
        #expect(streamStarts.current == 1)
        #expect(player.queuedTranslationSeconds >= 0.45)

        // Prolonged silence across 8+ sweep ticks on fresh unused conn 1 must NOT trigger another reset.
        try await Task.sleep(for: .milliseconds(450))
        #expect(connCount.current == 2)

        // Turn 2 travels on fresh conn 1; even with < 2.5 s output silence, idle reset still fires to conn 2.
        client.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) {
            translations.current == ["Turn one.", "Turn two."] && readyCount.current == 3
        })
        #expect(conn1Audio.current == 1)
        #expect(connCount.current == 3)
        #expect(streamStarts.current == 1)

        // Stopping immediately on the fresh idle conn 2 must skip the 7 s artificial drain.
        let beforeStop = ContinuousClock.now
        await client.finishLive()
        #expect(ContinuousClock.now - beforeStop < .seconds(1))
        #expect(terminal.current == ["finished"])
        #expect(conn2Audio.current == 0)
    }

    /// Fails if idle reset fires on an unused session, a transcribe-only session, a
    /// text-only (`wantsAudio == false`) session, or a quiet turn (< -40 dBFS RMS)
    /// whose source transcript arrived before its delayed voice translation; also
    /// verifies late `inputTranscription` after `outputTranscription` in text-only mode
    /// does not break `finishLive()`.
    @Test func idleResetSkipsUnusedTranscribeTextOnlyAndPendingVoiceTurns() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        // Below SilenceGate.hasActiveSpeech RMS threshold (328) so ONLY `lastSourceTextAt` protects it.
        let quietVoice = makePCM(sampleCount: 640, amplitude: 200)

        // 1. Unused, transcribe-only, and text-only sessions never reset; text-only late ASR still finishes cleanly.
        for (target, wantsAudio) in [(Optional("en"), true), (nil, false), (Optional("en"), false)] {
            let connCount = LockedBox(0)
            let server = try await LoopbackWebSocketServer { index, conn in
                connCount.withLock { $0 += 1 }
                LoopbackWebSocketServer.receiveText(conn) { text in
                    if text.contains("\"setup\"") {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "sk-\(index)"]])
                    } else if text.contains("\"realtimeInput\"") {
                        // Emit translation BEFORE source transcript to ensure `lastSourceTextAt` does not
                        // pollute `lastActiveSpeechSentAt` for `finishLive()`.
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "outputTranscription": ["text": "Test."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["inputTranscription": ["text": "测试。"]],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                    }
                }
            }
            defer { server.stop() }
            let terminal = LockedBox<[String]>([])
            let client = GeminiTranslationClient(
                config: .init(
                    auth: .developerAPIKey("test-key"),
                    sourceLanguage: "zh",
                    targetLanguage: target,
                    wantsAudio: wantsAudio,
                    customURL: server.url,
                    finishDrainMaxSeconds: 0.4,
                    sweepInterval: 0.05,
                    idleResetQuietWindow: 0.15
                ),
                diagnosticLabel: "test-idle-skip"
            )
            defer { client.close() }
            client.onEvent = { event in
                switch event.payload {
                case .finished: terminal.withLock { $0.append("finished") }
                case .failed(let m): terminal.withLock { $0.append("failed:\(m)") }
                default: break
                }
            }
            client.connect()
            #expect(await client.waitUntilReady(timeout: 5))
            if target == nil || !wantsAudio {
                client.sendAudio(loud)
            }
            try await Task.sleep(for: .milliseconds(350))
            #expect(connCount.current == 1)
            await client.finishLive()
            #expect(terminal.current == ["finished"])
        }

        // 2. Quiet speech (< -40 dBFS) whose source-only transcript arrives before delayed voice
        //    must defer idle reset via `lastSourceTextAt` until the delayed voice completes.
        let connCount = LockedBox(0)
        let turnCount = LockedBox(0)
        let server = try await LoopbackWebSocketServer { index, conn in
            connCount.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "pv-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let turn = turnCount.withLock { c -> Int in c += 1; return c }
                    if turn == 1 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "第一句。"],
                                "outputTranscription": ["text": "First."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                    } else if turn == 2 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["inputTranscription": ["text": "轻声延迟句。"]],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1_000)) {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": [
                                    "outputTranscription": ["text": "Delayed quiet voice."],
                                    "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                                ],
                            ])
                            for _ in 0..<10 {
                                LoopbackWebSocketServer.send(conn, json: [
                                    "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                                ])
                            }
                        }
                    }
                }
            }
        }
        defer { server.stop() }

        let translations = LockedBox<[String]>([])
        let client = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: server.url,
                finishDrainMaxSeconds: 0.3,
                idleResetQuietWindow: 1.5
            ),
            diagnosticLabel: "test-idle-pending-voice"
        )
        defer { client.close() }
        client.onEvent = { event in
            if case .translationComplete(let t) = event.payload, !t.isEmpty {
                translations.withLock { $0.append(t) }
            }
        }
        client.connect()
        #expect(await client.waitUntilReady(timeout: 5))
        client.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) { translations.current == ["First."] })
        // Send quiet speech (< -40 dBFS RMS) at 0.7 s; delayed voice arrives at ~1.7 s
        // (> 1.5 s from turn 1, < 1.5 s from ASR at 0.7 s), proving `lastSourceTextAt` protects it.
        try await Task.sleep(for: .milliseconds(700))
        client.sendAudio(quietVoice)
        #expect(await waitUntil(timeout: .seconds(5)) { translations.current == ["First.", "Delayed quiet voice."] })
        #expect(await waitUntil(timeout: .seconds(4)) { connCount.current == 2 })
    }

    /// Fails if an idle-reset candidate failure (transient or quota) disrupts the healthy
    /// active session or loops retries, if speech during candidate handshake stalls instead
    /// of staying on `active`, or if GoAway and idle reset double-rotate.
    @Test func idleResetPreservesActiveOnCandidateFailureOrSpeechAndYieldsToGoAway() async throws {
        let speechPCM = makePCM(sampleCount: 6_000, amplitude: 8_000)
        let silencePCM = makePCM(sampleCount: 6_000, amplitude: 20)
        let loud = makePCM(sampleCount: 640, amplitude: 8_000)
        let roomNoise = makePCM(sampleCount: 640, amplitude: 120)

        // Part A: Candidate rejected (WS 1008 quota) while continuous noise uploads -> active stays healthy, no retry loop.
        let connCountA = LockedBox(0)
        let conn1Rejected = LockedBox(false)
        let conn0Turns = LockedBox(0)
        let serverA = try await LoopbackWebSocketServer { index, conn in
            connCountA.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 0 {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "cf-0"]])
                    } else {
                        LoopbackWebSocketServer.close(conn, code: .protocolCode(.policyViolation), reason: "Quota exceeded: concurrent sessions")
                        conn1Rejected.withLock { $0 = true }
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let n = conn0Turns.withLock { c -> Int in c += 1; return c }
                    if n == 1 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "一。"],
                                "outputTranscription": ["text": "One."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                    } else if n == 6 {
                        // Later turn after candidate rejection still translates seamlessly on conn 0.
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "继续。"],
                                "outputTranscription": ["text": "Still healthy."],
                            ],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                    }
                }
            }
        }
        defer { serverA.stop() }

        let translationsA = LockedBox<[String]>([])
        let failuresA = LockedBox<[String]>([])
        let clientA = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: serverA.url,
                sweepInterval: 0.05,
                idleResetQuietWindow: 0.2
            ),
            diagnosticLabel: "test-idle-candidate-fail"
        )
        defer { clientA.close() }
        clientA.onEvent = { event in
            switch event.payload {
            case .translationComplete(let t): if !t.isEmpty { translationsA.withLock { $0.append(t) } }
            case .failed(let m): failuresA.withLock { $0.append(m) }
            default: break
            }
        }
        clientA.connect()
        #expect(await clientA.waitUntilReady(timeout: 5))
        clientA.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) { conn1Rejected.current })
        // Keep feeding room noise across multiple sweep ticks; must NOT loop retries or fail active conn 0.
        for _ in 0..<4 {
            clientA.sendAudio(roomNoise)
            try await Task.sleep(for: .milliseconds(70))
        }
        #expect(connCountA.current == 2)
        #expect(failuresA.current.isEmpty)
        #expect(!clientA.isFailed)
        clientA.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) {
            translationsA.current == ["One.", "Still healthy."]
        })

        // Part B: Speech arriving while candidate is handshaking cancels candidate and sends immediately on active conn 0.
        let candidateStarted = LockedBox(false)
        let conn0FrameCount = LockedBox(0)
        let conn1FrameCount = LockedBox(0)
        let serverB = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    if index == 0 {
                        LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "hs-0"]])
                    } else {
                        candidateStarted.withLock { $0 = true }
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
                            LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "hs-1"]])
                        }
                    }
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    let n = conn0FrameCount.withLock { c -> Int in c += 1; return c }
                    if n == 1 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "一。"],
                                "outputTranscription": ["text": "One."],
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                            ],
                        ])
                        for _ in 0..<10 {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                            ])
                        }
                    } else if n == 2 {
                        // Delay reply to 400 ms (AFTER candidate's 250 ms setupComplete) so the test
                        // fails if candidate wasn't cancelled and swapped away from active conn 0.
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(400)) {
                            LoopbackWebSocketServer.send(conn, json: [
                                "serverContent": [
                                    "inputTranscription": ["text": "立即可用。"],
                                    "outputTranscription": ["text": "Immediate on active."],
                                ],
                            ])
                            for _ in 0..<10 {
                                LoopbackWebSocketServer.send(conn, json: [
                                    "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                                ])
                            }
                        }
                    }
                } else if index == 1, text.contains("\"realtimeInput\"") {
                    conn1FrameCount.withLock { $0 += 1 }
                }
            }
        }
        defer { serverB.stop() }

        let translationsB = LockedBox<[String]>([])
        let readyCountB = LockedBox(0)
        let clientB = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: serverB.url,
                idleResetQuietWindow: 0.2
            ),
            diagnosticLabel: "test-idle-speech-cancels-candidate"
        )
        defer { clientB.close() }
        clientB.onEvent = { event in
            switch event.payload {
            case .sessionReady: readyCountB.withLock { $0 += 1 }
            case .translationComplete(let t): if !t.isEmpty { translationsB.withLock { $0.append(t) } }
            default: break
            }
        }
        clientB.connect()
        #expect(await clientB.waitUntilReady(timeout: 5))
        clientB.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) { candidateStarted.current })
        // User speaks while candidate is handshaking -> cancels candidate and stays on conn 0 past candidate's 250 ms setup.
        clientB.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(4)) {
            translationsB.current == ["One.", "Immediate on active."]
        })
        #expect(readyCountB.current == 1)
        #expect(conn1FrameCount.current == 0)

        // Part C: GoAway (0.15 s) takes priority over longer idleResetQuietWindow (2.5 s) with zero double rotation.
        let connCountC = LockedBox(0)
        let serverC = try await LoopbackWebSocketServer { index, conn in
            connCountC.withLock { $0 += 1 }
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(conn, json: ["setupComplete": ["sessionId": "ga-\(index)"]])
                } else if index == 0, text.contains("\"realtimeInput\"") {
                    LoopbackWebSocketServer.send(conn, json: [
                        "serverContent": [
                            "inputTranscription": ["text": "一。"],
                            "outputTranscription": ["text": "One."],
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": speechPCM.base64EncodedString()]]]],
                        ],
                    ])
                    for _ in 0..<10 {
                        LoopbackWebSocketServer.send(conn, json: [
                            "serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": silencePCM.base64EncodedString()]]]]],
                        ])
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                        LoopbackWebSocketServer.send(conn, json: ["goAway": ["timeLeft": "30s"]])
                    }
                }
            }
        }
        defer { serverC.stop() }

        let readyC = LockedBox(0)
        let clientC = GeminiTranslationClient(
            config: .init(
                auth: .developerAPIKey("test-key"),
                sourceLanguage: "zh",
                targetLanguage: "en",
                wantsAudio: true,
                customURL: serverC.url,
                goAwayQuietInputWindow: 0.15,
                idleResetQuietWindow: 2.5
            ),
            diagnosticLabel: "test-idle-goaway-priority"
        )
        defer { clientC.close() }
        clientC.onEvent = { event in
            if case .sessionReady = event.payload { readyC.withLock { $0 += 1 } }
        }
        clientC.connect()
        #expect(await clientC.waitUntilReady(timeout: 5))
        let sentAt = ContinuousClock.now
        clientC.sendAudio(loud)
        #expect(await waitUntil(timeout: .seconds(5)) { readyC.current == 2 })
        // Must rotate via GoAway (< 2.0 s), well before the 2.5 s idle reset window.
        #expect(ContinuousClock.now - sentAt < .seconds(2))
        let logsC = LogStore.shared.snapshot().map(\.message).filter { $0.contains("[test-idle-goaway-priority]") }
        #expect(!logsC.contains { $0.contains("idle reset") })
        try await Task.sleep(for: .milliseconds(800))
        #expect(connCountC.current == 2)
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
