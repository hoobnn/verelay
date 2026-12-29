import Foundation

/// Streams 16 kHz PCM to Doubao simultaneous interpretation 2.0 (豆包同声传译
/// 2.0, Volcengine) and reports transcript, translation and — in
/// speech-to-speech mode — the translation spoken in the speaker's own
/// cloned voice.
///
/// Protocol: protobuf frames over one WebSocket; see `DoubaoProtocol`.
/// https://www.volcengine.com/docs/6561/1756902
///
/// Like `QwenTranslationClient`, one client handles one direction, and it reports
/// through the same `TranslationEvent`s so the board, the audio router
/// and the recorder are shared.
///
/// The service has no item IDs and cuts at clauses; `DoubaoSegmenter` groups
/// them into one card per sentence, keyed `seg-n` within the socket's session.
nonisolated final class DoubaoTranslationClient: LiveTranslationSession, TranslationSocketDelegate, @unchecked Sendable {
    struct Config: Sendable {
        /// Console App ID. Empty selects the newer single API key login, in
        /// which `accessToken` is that key.
        var appID: String
        /// Access Token (with an App ID) or API Key (without one).
        var accessToken: String
        var resourceID: String = DoubaoTranslationClient.resourceID
        /// The language being spoken. The service does not detect it.
        var sourceLanguage: String
        /// nil transcribes: the service still needs a target, so one is
        /// picked and its translation discarded.
        var targetLanguage: String?
        /// Requests speech-to-speech, the translation spoken aloud.
        var wantsAudio: Bool
        var phrases: [String: String] = [:]
        var voice: TranslationVoice = .preset
        /// A stock speaker for `.preset`. Empty uses `defaultSpeakerID`:
        /// leaving the speaker out would make the service clone the voice,
        /// which is exactly what turning cloning off asks it not to do.
        var presetSpeakerID: String = ""

        var mode: DoubaoProtocol.Mode {
            wantsAudio && targetLanguage != nil ? .speechToSpeech : .speechToText
        }

        /// What the service is asked to translate into.
        var effectiveTargetLanguage: String {
            targetLanguage ?? (sourceLanguage == "zh" ? "en" : "zh")
        }

        func startSession(id: String) -> DoubaoProtocol.StartSession {
            var start = DoubaoProtocol.StartSession(
                sessionID: id,
                userID: "verelay",
                mode: mode,
                sourceLanguage: sourceLanguage,
                targetLanguage: effectiveTargetLanguage,
                glossary: targetLanguage == nil ? [:] : phrases
            )
            if mode == .speechToSpeech {
                switch voice {
                case .cloned(let id):
                    start.speakerID = id
                    start.isCustomSpeaker = true
                    start.ttsResourceID = DoubaoTranslationClient.cloneResourceID
                case .cloneOnce, .cloneEachReply:
                    // No speaker: the service clones whoever is talking,
                    // continuously, which covers both frequencies.
                    break
                case .preset:
                    start.speakerID = presetSpeakerID.isEmpty
                        ? DoubaoTranslationClient.defaultSpeakerID : presetSpeakerID
                    start.ttsResourceID = DoubaoTranslationClient.presetResourceID
                }
            }
            return start
        }
    }

    static let url = URL(string: "wss://openspeech.bytedance.com/api/v4/ast/v2/translate")!
    static let resourceID = "volc.service_type.10053"
    /// Synthesis resources for a stock speaker and for a trained `S_` voice.
    static let presetResourceID = "seed-tts-2.0"
    static let cloneResourceID = "seed-icl-2.0"
    /// A multilingual stock voice, for when cloning is off and none is set.
    static let defaultSpeakerID = "zh_female_vv_uranus_bigtts"

    /// Languages Seed LiveInterpret 2.0 translates between, among the ones
    /// the app offers. Korean and Russian are not among them.
    static let supportedLanguages: Set<String> = ["zh", "en", "ja", "fr", "de", "es", "pt", "id"]

    /// Read once, as in `QwenTranslationClient`.
    private static let tracesFrames =
        ProcessInfo.processInfo.environment["CALLAUDIO_DEBUG"] != nil

    private let config: Config
    private let diagnosticLabel: String
    private let socket: TranslationSocket

    var onEvent: (@Sendable (TranslationEvent) -> Void)?

    /// Like everything mutable here, touched only on the socket's queue.
    private var segmenter: DoubaoSegmenter
    private var pauseTimer: DispatchWorkItem?
    /// How long a card left mid-sentence waits for its next clause. Only a
    /// fallback for a silence the service does not report: it sends a clause
    /// once it is over, so a long one is seconds of nothing by itself.
    private static let pauseTimeout: TimeInterval = 8

    init(config: Config, diagnosticLabel: String = "unspecified") {
        self.config = config
        self.diagnosticLabel = diagnosticLabel
        segmenter = DoubaoSegmenter(translates: config.targetLanguage != nil)
        socket = TranslationSocket(options: .init(
            service: "Doubao",
            replayBudgetBytes: 64_000, // two seconds at 16 kHz mono Int16
            refusalAdvice: "Check the API key and that the service is enabled."
        ), label: diagnosticLabel)
        socket.delegate = self
    }

    // MARK: - session

    var isFailed: Bool { socket.isFailed }
    func connect() { socket.connect() }
    func close() { socket.close() }
    func waitUntilReady(timeout: TimeInterval) async -> Bool { await socket.waitUntilReady(timeout: timeout) }
    func finish() async { await socket.finish { .data(DoubaoProtocol.finishSession(sessionID: $0)) } }
    func sendAudio(_ pcm: Data) { socket.queue.async { [self] in socket.send(audio: pcm) } }

    // MARK: - socket

    func socketRequest() -> URLRequest? {
        var request = URLRequest(url: Self.url)
        request.timeoutInterval = 30
        if config.appID.isEmpty {
            request.setValue(config.accessToken, forHTTPHeaderField: "X-Api-Key")
        } else {
            // The speech products disagree on the App ID header's name; the
            // one a product does not use is ignored.
            request.setValue(config.appID, forHTTPHeaderField: "X-Api-App-Key")
            request.setValue(config.appID, forHTTPHeaderField: "X-Api-App-Id")
            request.setValue(config.accessToken, forHTTPHeaderField: "X-Api-Access-Key")
        }
        request.setValue(config.resourceID, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")
        return request
    }

    func socketOpeningFrame(sessionID: String) -> URLSessionWebSocketTask.Message {
        segmenter.reset(streamID: sessionID)
        return .data(DoubaoProtocol.startSession(config.startSession(id: sessionID)))
    }

    func socketFrame(audio: Data, sessionID: String) -> URLSessionWebSocketTask.Message {
        .data(DoubaoProtocol.audioChunk(sessionID: sessionID, pcm: audio))
    }

    func socketReceived(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .data(let data): handle(frame: data)
        case .string(let text): handle(text: text)
        @unknown default: break
        }
    }

    /// The next socket starts a new stream, so a held clause ends here.
    func socketWillDrop() {
        pauseTimer?.cancel()
        emit(segmenter.closeSource())
        // A dropped stream will not deliver `ttsSentenceEnd`; close audio
        // state while letting already-queued user PCM drain cleanly.
        emit(.audioStreamEnded)
    }

    func socketFailed(_ message: String) {
        pauseTimer?.cancel()
        emit(.failed(message))
    }

    // MARK: - receiving

    /// A text frame is the gateway's own error, sent as JSON before it closes.
    private func handle(text: String) {
        BridgeLog.socket.error(
            "[\(self.diagnosticLabel)] doubao text frame: \(String(text.prefix(600)))"
        )
        handleServiceError(text)
    }

    private func handle(frame: Data) {
        let response: DoubaoProtocol.Response
        do {
            response = try DoubaoProtocol.decodeResponse(frame)
        } catch {
            BridgeLog.socket.error(
                "[\(self.diagnosticLabel)] undecodable doubao frame: \(String(describing: error))"
            )
            return
        }
        if Self.tracesFrames {
            let line = "<< doubao event=\(response.event) status=\(response.statusCode) start=\(response.startTime) end=\(response.endTime) speaker=\(response.speakerChanged) muted=\(response.mutedDuration) text=\(response.text.prefix(200)) audio=\(response.data.count)B"
            FileHandle.standardError.write(Data((line + "\n").utf8))
            BridgeLog.socket.notice("\(line)")
        }
        apply(response)
    }

    /// Maps one decoded frame onto the shared events. Internal so the tests
    /// can drive it with frames built by `encodeResponseForTesting`.
    func apply(_ response: DoubaoProtocol.Response) {
        if response.isError {
            handleServiceError("\(response.statusCode): \(response.message)")
            return
        }
        guard let kind = response.kind else {
            BridgeLog.socket.notice("unhandled doubao event: \(response.event)")
            return
        }
        switch kind {
        case .sessionStarted:
            emit(.streamStarted(socket.sessionID))
            emit(.sessionReady)
            socket.sessionStarted()

        case .sessionFinished:
            emit(segmenter.finish())
            socket.sessionFinished { if socket.isClosing { emit(.finished) } }
            // Unless we asked, the service ended an idle session on its own.
            socket.drop(reason: "service finished the session")

        case .sessionFailed, .sessionCanceled:
            handleServiceError(response.message.isEmpty
                ? "session \(kind == .sessionFailed ? "failed" : "canceled")"
                : response.message)

        case .sourceSubtitleStart:
            pauseTimer?.cancel()
            emit(segmenter.beginSource(at: response.startTime, speakerChanged: response.speakerChanged))
        case .sourceSubtitleResponse:
            pauseTimer?.cancel()
            emit(segmenter.appendSource(response.text, at: response.startTime))
        case .sourceSubtitleEnd:
            emit(segmenter.endSource(response.text, at: response.endTime))
            // Speech stopped is what lets the player catch up on a backlog.
            emit(.speechStopped)
            schedulePauseTimer()

        case .translationSubtitleStart:
            emit(segmenter.beginTranslation(at: response.startTime))
        case .translationSubtitleResponse:
            emit(segmenter.appendTranslation(response.text, at: response.startTime))
        case .translationSubtitleEnd:
            emit(segmenter.endTranslation(response.text, at: response.endTime))

        case .audioMuted:
            // Sent from the second second of silence on.
            emit(segmenter.closeSource())

        case .ttsResponse:
            guard emitAudio(response.data) else { return }
        case .ttsSentenceEnd:
            // The closing frame may carry the sentence's last audio.
            guard emitAudio(response.data) else { return }
            emit(.audioComplete)
        case .ttsSentenceStart, .usageResponse:
            break

        case .startSession, .finishSession, .taskRequest, .updateConfig:
            break
        }
    }

    /// Target PCM at 24 kHz is Float32 on the wire. Every consumer of our
    /// shared audio event (player, recorder, call agent) takes Int16 instead.
    private func emitAudio(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        guard let pcm = Self.playerPCM(from: data) else {
            socket.fail("Doubao returned an incomplete Float32 audio sample")
            return false
        }
        emit(.audio(pcm))
        return true
    }

    static func playerPCM(from floatPCM: Data) -> Data? {
        guard floatPCM.count.isMultiple(of: 4) else { return nil }
        var pcm = Data(count: floatPCM.count / 2)
        floatPCM.withUnsafeBytes { source in
            pcm.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                for sample in 0..<(floatPCM.count / 4) {
                    let bits = source.loadUnaligned(fromByteOffset: sample * 4, as: UInt32.self)
                    let value = Float(bitPattern: UInt32(littleEndian: bits))
                    let normalized = value.isFinite ? max(-1, min(1, value)) : 0
                    let signed = Int16(clamping: Int((normalized * 32_768).rounded()))
                    let encoded = UInt16(bitPattern: signed)
                    destination[sample * 2] = UInt8(truncatingIfNeeded: encoded)
                    destination[sample * 2 + 1] = UInt8(truncatingIfNeeded: encoded >> 8)
                }
            }
        }
        return pcm
    }

    private func schedulePauseTimer() {
        pauseTimer?.cancel()
        guard segmenter.isWaitingForMore else { return }
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.emit(self.segmenter.closeSource())
        }
        pauseTimer = timer
        socket.queue.asyncAfter(deadline: .now() + Self.pauseTimeout, execute: timer)
    }

    /// The service's own "try again" answers: busy servers and packets that
    /// timed out in transit. Checked before the fatal words, since their
    /// codes share the client-error range.
    static let transientErrors = [
        "55000031", "45000081", "busy", "timeout", "timed out", "try again",
    ]

    static func isTransient(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return transientErrors.contains { lowered.contains($0) }
    }

    private func handleServiceError(_ message: String) {
        if Self.isTransient(message) {
            socket.drop(reason: "service error: \(message)")
            return
        }
        let lowered = message.lowercased()
        let fatal = [
            "auth", "unauthorized", "forbidden", "invalid", "permission", "denied",
            "quota", "arrear", "insufficient", "not found", "resource", "license",
            "45000", "unsupported",
        ]
        if !socket.everStarted || fatal.contains(where: { lowered.contains($0) }) {
            socket.fail("Doubao: \(message)")
            return
        }
        socket.drop(reason: "service error: \(message)")
    }

    // MARK: - events

    private func emit(_ event: TranslationEvent) {
        onEvent?(event)
    }

    private func emit(_ events: [TranslationEvent]) {
        for event in events { emit(event) }
    }

    #if DEBUG
    /// Runs `apply` on the client's queue, as a socket frame would.
    func applyForTesting(_ response: DoubaoProtocol.Response) {
        socket.queue.sync { apply(response) }
    }

    func markStartedForTesting() { socket.markStartedForTesting() }
    #endif
}
