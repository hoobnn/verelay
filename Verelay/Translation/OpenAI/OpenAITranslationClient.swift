import Foundation

/// Streams PCM to OpenAI's dedicated translation endpoint and reports source
/// text, translation and translated speech.
///
/// https://developers.openai.com/api/docs/guides/realtime-translation
///
/// The service is one continuous stream: no turns, no sentence events, and
/// text as bare increments. `StreamSegmentTracker` cuts that into cards.
/// It always speaks, in a voice that follows the speaker, and takes neither
/// a voice nor a glossary.
nonisolated final class OpenAITranslationClient: LiveTranslationSession, TranslationSocketDelegate, @unchecked Sendable {
    struct Config: Sendable {
        var apiKey: String
        /// Empty uses OpenAI itself.
        var baseURL: String = ""
        /// Not sent: the service detects it. Used to cut and join text.
        var sourceLanguage: String
        /// nil transcribes. The service still needs a target, so one is
        /// picked and its output discarded.
        var targetLanguage: String?
        var wantsAudio: Bool

        var url: URL? { Self.translationURL(baseURL: baseURL) }

        /// Used for preflight as well as constructing the actual request.
        static func translationURL(baseURL: String) -> URL? {
            let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
                  var components = URLComponents(
                string: trimmed.isEmpty ? OpenAITranslationClient.defaultBaseURL : trimmed
            ), let host = components.host, !host.isEmpty,
               host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
               components.rangeOfPort == nil || (1...65535).contains(components.port ?? 0),
               components.fragment == nil else { return nil }
            switch components.scheme?.lowercased() {
            case "https", "wss": components.scheme = "wss"
            case "http", "ws": components.scheme = "ws"
            default: return nil
            }
            while components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
            components.percentEncodedPath += "/realtime/translations"
            components.queryItems = [.init(name: "model", value: OpenAITranslationClient.modelName)]
            return components.url
        }

        var sessionUpdate: [String: Any] {
            ["type": "session.update", "session": ["audio": [
                // Source text comes only when a transcription model is named.
                "input": ["transcription": ["model": OpenAITranslationClient.transcriptionModel]],
                "output": ["language": targetLanguage ?? (sourceLanguage == "zh" ? "en" : "zh")],
            ]]]
        }
    }

    static let defaultBaseURL = "https://api.openai.com/v1"
    static let modelName = "gpt-realtime-translate"
    static let transcriptionModel = "gpt-realtime-whisper"

    private static let tickInterval: TimeInterval = 0.5

    private let config: Config
    private let diagnosticLabel: String
    private let socket: TranslationSocket

    var onEvent: (@Sendable (TranslationEvent) -> Void)?

    // Everything mutable below is touched only on the socket's queue.
    private var upsampler = PCMUpsampler()
    private var segments: StreamSegmentTracker
    private var audioGate = OutputAudioGate()
    private var lastSpeechAt = Date.distantPast
    private var heardVoiceSinceTick = false
    private var ticker: DispatchSourceTimer?

    init(config: Config, diagnosticLabel: String = "unspecified") {
        self.config = config
        self.diagnosticLabel = diagnosticLabel
        segments = StreamSegmentTracker(
            sourceLanguage: config.sourceLanguage, targetLanguage: config.targetLanguage
        )
        socket = TranslationSocket(options: .init(
            service: "OpenAI",
            replayBudgetBytes: 96_000, // two seconds at 24 kHz mono Int16
            sampleRate: 24_000,
            // Flushing can take a while; the guide allows 15 s.
            finishTimeout: 10,
            refusalAdvice: "Check the API key and that the account can use \(Self.modelName)."
        ), label: diagnosticLabel)
        socket.delegate = self
    }

    deinit { ticker?.cancel() }

    // MARK: - session

    var isFailed: Bool { socket.isFailed }
    func waitUntilReady(timeout: TimeInterval) async -> Bool { await socket.waitUntilReady(timeout: timeout) }
    func finish() async {
        await socket.finish { _ in Self.message(["type": "session.close"]) }
        stopTicking()
    }

    func connect() {
        socket.connect()
        socket.queue.async { [self] in
            guard ticker == nil, !socket.isFailed else { return }
            let timer = DispatchSource.makeTimerSource(queue: socket.queue)
            timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval,
                           leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            ticker = timer
            timer.resume()
        }
    }

    func close() {
        socket.close()
        stopTicking()
    }

    private func stopTicking() {
        socket.queue.async { [self] in
            ticker?.cancel()
            ticker = nil
        }
    }

    func sendAudio(_ pcm: Data) {
        socket.queue.async { [self] in socket.send(audio: upsampler.process(pcm)) }
    }

    /// Silence has no event of its own, so both the speech and the card end
    /// by the clock.
    private func tick() {
        if audioGate.isActive, Date().timeIntervalSince(lastSpeechAt) >= 1 {
            emitAudio(audioGate.closeIfActive(), closeStatus: "completed")
        }
        emit(segments.accept(
            inputText: nil, outputText: nil, hadVoiceAudio: heardVoiceSinceTick,
            sampleCount: Int(Self.tickInterval * 24_000)
        ))
        heardVoiceSinceTick = false
    }

    // MARK: - socket

    func socketRequest() -> URLRequest? {
        guard let url = config.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    func socketOpeningFrame(sessionID: String) -> URLSessionWebSocketTask.Message {
        Self.message(config.sessionUpdate)
    }

    /// Built by hand: Base64 needs no JSON escaping, and this runs 25 times
    /// a second per direction.
    func socketFrame(audio: Data, sessionID: String) -> URLSessionWebSocketTask.Message {
        .string(#"{"type":"session.input_audio_buffer.append","audio":""#
            + audio.base64EncodedString() + #""}"#)
    }

    func socketReceived(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text): handle(Data(text.utf8))
        case .data(let data): handle(data)
        @unknown default: break
        }
    }

    func socketWillDrop() { flush(status: "interrupted") }

    func socketFailed(_ message: String) {
        ticker?.cancel()
        ticker = nil
        onEvent?(.failed(message))
    }

    private static func message(_ event: [String: Any]) -> URLSessionWebSocketTask.Message {
        // Only ever literals of strings, which always encode.
        .string((try? JSONSerialization.data(withJSONObject: event)).map { String(decoding: $0, as: UTF8.self) } ?? "{}")
    }

    // MARK: - receiving

    private func handle(_ data: Data) {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "session.updated":
            guard !socket.isStarted else { return }
            segments.resetStream(socket.sessionID)
            onEvent?(.streamStarted(socket.sessionID))
            onEvent?(.sessionReady)
            socket.sessionStarted()

        case "session.input_transcript.delta":
            accept(input: event["delta"] as? String, output: nil)
        case "session.output_transcript.delta":
            accept(input: nil, output: event["delta"] as? String)

        case "session.output_audio.delta":
            guard config.targetLanguage != nil,
                  let encoded = event["delta"] as? String, let pcm = Data(base64Encoded: encoded) else { return }
            let gated = audioGate.process(pcm)
            if gated.hadVoiceAudio || audioGate.isActive { lastSpeechAt = Date() }
            if gated.hadVoiceAudio { heardVoiceSinceTick = true }
            emitAudio(gated.actions, closeStatus: "completed")

        case "session.closed":
            socket.sessionFinished {
                flush(status: "completed")
                if socket.isClosing { onEvent?(.finished) }
            }
            socket.drop(reason: "service closed the session")

        case "error":
            handleError(event["error"] as? [String: Any] ?? [:])
        default:
            break
        }
    }

    private func handleError(_ error: [String: Any]) {
        let code = error["code"] as? String ?? error["type"] as? String ?? "error"
        let message = error["message"] as? String ?? code
        if code == "session_expired" {
            socket.drop(reason: message)
            return
        }
        let fatal = ["insufficient_quota", "invalid_api_key", "model_not_found", "billing", "permission"]
        if !socket.everStarted || fatal.contains(where: code.contains) {
            socket.fail("OpenAI: \(message)")
            return
        }
        // Most errors leave the session usable, as the reference says.
        BridgeLog.socket.error(
            "[\(self.diagnosticLabel)] openai error \(code): \(message)"
        )
    }

    // MARK: - events

    private func accept(input: String?, output: String?) {
        emit(segments.accept(inputText: input, outputText: output, hadVoiceAudio: false, sampleCount: 0))
    }

    private func flush(status: String) {
        emitAudio(audioGate.closeIfActive(), closeStatus: status)
        emit(segments.closeOpen(status: status))
    }

    private func emit(_ events: [TranslationEvent]) {
        for event in events { onEvent?(event) }
    }

    private func emitAudio(_ actions: [OutputAudioGate.Action], closeStatus: String) {
        guard config.wantsAudio else { return }
        func emit(_ event: TranslationEvent, _ id: String) {
            onEvent?(.identified(.init(streamID: socket.sessionID, itemID: nil, responseID: id), event))
        }
        for action in actions {
            switch action {
            case .opened(let id): emit(.responseOpened, id)
            case .audio(let id, let pcm): emit(.audio(pcm), id)
            case .closed(let id):
                emit(.audioComplete, id)
                emit(.responseFinished(closeStatus), id)
            }
        }
    }
}
