import os
import AppKit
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
nonisolated final class OpenAITranslationClient: NSObject, LiveTranslationSession, @unchecked Sendable {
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

        var url: URL? {
            let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var components = URLComponents(
                string: trimmed.isEmpty ? OpenAITranslationClient.defaultBaseURL : trimmed
            ), components.host != nil else { return nil }
            switch components.scheme {
            case "https", "wss": components.scheme = "wss"
            case "http", "ws": components.scheme = "ws"
            default: return nil
            }
            while components.path.hasSuffix("/") { components.path.removeLast() }
            components.path += "/realtime/translations"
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

    // Timings mirror `TranslationClient`'s; see there for how they were chosen.
    private static let pingInterval: TimeInterval = 5
    private static let pongTimeout: TimeInterval = 9
    private static let maximumReconnectDelay: TimeInterval = 8
    private static let dormantAfter: TimeInterval = 10
    private static let earlyRetryLimit = 3
    /// Flushing a finished stream can take a while; the guide allows 15 s.
    private static let finishTimeout: TimeInterval = 10
    private static let tickInterval: TimeInterval = 0.5
    /// Two seconds at 24 kHz mono Int16.
    private static let replayBudgetBytes = 96_000

    private let config: Config
    private let diagnosticLabel: String
    private let urlSession: URLSession
    /// Every piece of mutable state below is touched only on this queue.
    private let queue = DispatchQueue(label: "com.ikuyu.verelay.openai")
    private let stateLock = NSLock()
    private var failedFlag = false

    var onEvent: (@Sendable (TranslationClient.Event) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var sessionID = ""
    private var isStarted = false
    private var isRetired = false
    private var isClosing = false
    private var isDormant = false
    private var isReconnecting = false
    private var everStarted = false
    private var reconnectAttempts = 0
    private var lastAudioAt = Date()
    private var lastPingAt = Date.distantPast
    private var pingOutstandingSince: Date?
    private var ticker: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?

    private var upsampler = PCMUpsampler()
    /// 24 kHz audio held until the session is ready, oldest dropped first.
    private var heldAudio: [Data] = []
    private var heldBytes = 0
    /// One send in flight; audio queued behind a slow link is bounded.
    private var outbound: [(text: String, audioBytes: Int)] = []
    private var sendInFlight = false

    private var readyWaiters: [CheckedContinuation<Bool, Never>] = []
    private var finishWaiter: CheckedContinuation<Void, Never>?

    private var segments: StreamSegmentTracker
    private var audioGate = OutputAudioGate()
    private var lastSpeechAt = Date.distantPast
    private var heardVoiceSinceTick = false

    init(config: Config, diagnosticLabel: String = "unspecified") {
        self.config = config
        self.diagnosticLabel = diagnosticLabel
        segments = StreamSegmentTracker(
            sourceLanguage: config.sourceLanguage, targetLanguage: config.targetLanguage
        )
        let callbackQueue = OperationQueue()
        callbackQueue.name = "com.ikuyu.verelay.openai.websocket"
        callbackQueue.maxConcurrentOperationCount = 1
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .responsiveData
        configuration.waitsForConnectivity = false
        urlSession = URLSession(configuration: configuration, delegate: nil, delegateQueue: callbackQueue)
        super.init()
    }

    var isFailed: Bool { stateLock.withLock { failedFlag } }

    private func setFailed(_ value: Bool) { stateLock.withLock { failedFlag = value } }

    // MARK: - lifecycle

    func connect() {
        queue.async { [self] in
            guard task == nil, !isRetired else { return }
            lastAudioAt = Date()
            open()
            guard !isRetired else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval,
                           leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            ticker = timer
            timer.resume()
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.queue.async { self?.drop(reason: "system woke from sleep") }
            }
        }
    }

    private func open() {
        guard let url = config.url else {
            fail("OpenAI: the base URL is not valid")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let task = urlSession.webSocketTask(with: request)
        self.task = task
        generation &+= 1
        sessionID = UUID().uuidString
        isStarted = false
        isDormant = false
        pingOutstandingSince = nil
        lastPingAt = Date()
        outbound.removeAll()
        sendInFlight = false
        setFailed(false)
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel, privacy: .public)] connecting to \(Self.modelName, privacy: .public)"
        )
        task.resume()
        receive(generation: generation)
        send(config.sessionUpdate)
    }

    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if isRetired || (isFailed && !isReconnecting) {
                    continuation.resume(returning: false); return
                }
                if isStarted { continuation.resume(returning: true); return }
                readyWaiters.append(continuation)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.resolveReady(false) }
            }
        }
    }

    private func resolveReady(_ ready: Bool) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: ready) }
    }

    /// Asks the service to flush, and waits for it to say it has.
    func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard isStarted, task != nil, !isClosing else { continuation.resume(); return }
                isClosing = true
                finishWaiter = continuation
                send(["type": "session.close"])
                queue.asyncAfter(deadline: .now() + Self.finishTimeout) { [weak self] in
                    self?.resolveFinish()
                }
            }
        }
        close()
    }

    private func resolveFinish() {
        finishWaiter?.resume()
        finishWaiter = nil
    }

    func close() {
        queue.async { [self] in
            isRetired = true
            isClosing = true
            isStarted = false
            setFailed(true)
            ticker?.cancel()
            ticker = nil
            if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
            wakeObserver = nil
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            outbound.removeAll()
            heldAudio.removeAll()
            heldBytes = 0
            resolveReady(false)
            resolveFinish()
            urlSession.invalidateAndCancel()
        }
    }

    /// Ends the current socket and, unless retired, opens another.
    private func drop(reason: String) {
        guard !isRetired, !isClosing, task != nil else { return }
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel, privacy: .public)] openai socket dropped: \(reason, privacy: .public)"
        )
        flush(status: "interrupted")
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isStarted = false
        setFailed(true)
        guard everStarted || reconnectAttempts < Self.earlyRetryLimit else {
            fail("OpenAI: could not start a session: \(reason)")
            return
        }
        scheduleReconnect(reason: reason)
    }

    private func scheduleReconnect(reason: String, immediately: Bool = false) {
        guard !isRetired, !isReconnecting else { return }
        if !immediately, everStarted, Date().timeIntervalSince(lastAudioAt) >= Self.dormantAfter {
            // Reopened by the next audio; an idle session is still billed.
            isDormant = true
            reconnectAttempts = 0
            return
        }
        isReconnecting = true
        reconnectAttempts += 1
        let delay = immediately ? 0 : min(
            Self.maximumReconnectDelay, pow(2, Double(reconnectAttempts - 1)) * 0.25
        )
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.isReconnecting = false
            guard !self.isRetired, self.task == nil else { return }
            self.open()
        }
    }

    /// Retires the session with a message the user sees.
    private func fail(_ message: String) {
        BridgeLog.socket.error(
            "[\(self.diagnosticLabel, privacy: .public)] openai failed: \(message, privacy: .public)"
        )
        onEvent?(.failed(message))
        close()
    }

    /// Runs twice a second: silence has no event of its own, so both the
    /// speech and the card end by the clock. Also pings the socket.
    private func tick() {
        let now = Date()
        if audioGate.isActive, now.timeIntervalSince(lastSpeechAt) >= 1 {
            emitAudio(audioGate.closeIfActive(), closeStatus: "completed")
        }
        emit(segments.accept(
            inputText: nil, outputText: nil, hadVoiceAudio: heardVoiceSinceTick,
            sampleCount: Int(Self.tickInterval * 24_000)
        ))
        heardVoiceSinceTick = false

        guard !isRetired, !isClosing, let task else { return }
        if let since = pingOutstandingSince {
            if now.timeIntervalSince(since) >= Self.pongTimeout { drop(reason: "no pong") }
            return
        }
        guard now.timeIntervalSince(lastPingAt) >= Self.pingInterval else { return }
        lastPingAt = now
        pingOutstandingSince = now
        let pinged = generation
        task.sendPing { [weak self] error in
            self?.queue.async {
                guard let self, pinged == self.generation else { return }
                if let error {
                    self.drop(reason: "ping failed: \(error.localizedDescription)")
                } else {
                    self.pingOutstandingSince = nil
                }
            }
        }
    }

    // MARK: - sending

    func sendAudio(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        queue.async { [self] in
            guard !isRetired, !isClosing else { return }
            lastAudioAt = Date()
            let audio = upsampler.process(pcm)
            guard !audio.isEmpty else { return }
            guard isStarted, task != nil else {
                heldAudio.append(audio)
                heldBytes += audio.count
                while heldBytes > Self.replayBudgetBytes, !heldAudio.isEmpty {
                    heldBytes -= heldAudio.removeFirst().count
                }
                if isDormant {
                    isDormant = false
                    scheduleReconnect(reason: "audio resumed", immediately: true)
                }
                return
            }
            sendChunk(audio)
        }
    }

    private func sendChunk(_ audio: Data) {
        var queued = outbound.reduce(0) { $0 + $1.audioBytes }
        while queued + audio.count > Self.replayBudgetBytes,
              let stale = outbound.firstIndex(where: { $0.audioBytes > 0 }) {
            queued -= outbound.remove(at: stale).audioBytes
        }
        send(["type": "session.input_audio_buffer.append", "audio": audio.base64EncodedString()],
             audioBytes: audio.count)
    }

    private func send(_ event: [String: Any], audioBytes: Int = 0) {
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        outbound.append((String(decoding: data, as: UTF8.self), audioBytes))
        pump()
    }

    private func pump() {
        guard !sendInFlight, !outbound.isEmpty, let task else { return }
        let next = outbound.removeFirst()
        sendInFlight = true
        let sent = generation
        task.send(.string(next.text)) { [weak self] error in
            self?.queue.async {
                guard let self, sent == self.generation else { return }
                self.sendInFlight = false
                if let error, !self.isClosing {
                    // The receive side knows why; give it the first word.
                    self.queue.asyncAfter(deadline: .now() + 0.2) {
                        guard sent == self.generation else { return }
                        self.drop(reason: "send failed: \(error.localizedDescription)")
                    }
                    return
                }
                self.pump()
            }
        }
    }

    // MARK: - receiving

    private func receive(generation: Int) {
        guard generation == self.generation, let task else { return }
        task.receive { [weak self] result in
            self?.queue.async {
                guard let self, generation == self.generation else { return }
                switch result {
                case .failure(let error):
                    if self.isClosing { self.setFailed(true); self.resolveFinish(); return }
                    // A refused handshake: retrying the same key cannot help.
                    if !self.isStarted, let status = (task.response as? HTTPURLResponse)?.statusCode,
                       (400..<500).contains(status), status != 408, status != 429 {
                        self.fail("OpenAI refused the connection (HTTP \(status)). Check the API key and that the account can use \(Self.modelName).")
                        return
                    }
                    self.drop(reason: "receive failed: \(error.localizedDescription)")
                case .success(let message):
                    switch message {
                    case .string(let text): self.handle(Data(text.utf8))
                    case .data(let data): self.handle(data)
                    @unknown default: break
                    }
                    self.receive(generation: generation)
                }
            }
        }
    }

    private func handle(_ data: Data) {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "session.updated":
            guard !isStarted else { return }
            isStarted = true
            everStarted = true
            reconnectAttempts = 0
            segments.resetStream(sessionID)
            onEvent?(.streamStarted(sessionID))
            onEvent?(.sessionReady)
            resolveReady(true)
            let carried = heldAudio
            heldAudio.removeAll()
            heldBytes = 0
            for chunk in carried { sendChunk(chunk) }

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
            flush(status: "completed")
            if isClosing {
                onEvent?(.finished)
                resolveFinish()
            } else {
                drop(reason: "service closed the session")
            }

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
            drop(reason: message)
            return
        }
        let fatal = ["insufficient_quota", "invalid_api_key", "model_not_found", "billing", "permission"]
        if !everStarted || fatal.contains(where: code.contains) {
            fail("OpenAI: \(message)")
            return
        }
        // Most errors leave the session usable, as the reference says.
        BridgeLog.socket.error(
            "[\(self.diagnosticLabel, privacy: .public)] openai error \(code, privacy: .public): \(message, privacy: .public)"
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

    private func emit(_ events: [TranslationClient.Event]) {
        for event in events { onEvent?(event) }
    }

    private func emitAudio(_ actions: [OutputAudioGate.Action], closeStatus: String) {
        guard config.wantsAudio else { return }
        func emit(_ event: TranslationClient.Event, _ id: String) {
            onEvent?(.identified(.init(streamID: sessionID, itemID: nil, responseID: id), event))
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

/// 16 kHz to 24 kHz mono Int16, the only rate the service takes. Linear
/// interpolation, continuous across chunks.
nonisolated struct PCMUpsampler {
    private var previous: Int16?
    /// Next output's position after `previous`, in thirds of an input sample.
    private var position = 0
    private var oddByte: UInt8?

    mutating func process(_ pcm: Data) -> Data {
        var bytes = Data()
        if let oddByte { bytes.append(oddByte) }
        bytes.append(pcm)
        oddByte = bytes.count.isMultiple(of: 2) ? nil : bytes.popLast()

        var samples = previous.map { [$0] } ?? []
        samples.reserveCapacity(bytes.count / 2 + 1)
        bytes.withUnsafeBytes { raw in
            for offset in stride(from: 0, to: raw.count - 1, by: 2) {
                samples.append(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            }
        }
        guard let last = samples.last else { return Data() }
        var output: [Int16] = []
        output.reserveCapacity(samples.count * 3 / 2 + 1)
        while position / 3 + 1 < samples.count {
            let first = Int(samples[position / 3]), second = Int(samples[position / 3 + 1])
            output.append(Int16(first + (second - first) * (position % 3) / 3).littleEndian)
            position += 2
        }
        position -= (samples.count - 1) * 3
        previous = last
        return output.withUnsafeBytes { Data($0) }
    }
}
