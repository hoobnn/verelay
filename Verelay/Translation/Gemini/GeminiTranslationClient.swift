import AppKit
import Foundation
import Network

// MARK: - Gemini Live Translate Client

/// Streams 16 kHz mono Int16 PCM to Google Gemini 4 Live Translate and emits
/// `TranslationEvent`s compatible with `SubtitleModel`, `ResponseAudioRouter`,
/// `DiagnosticsModel`, and `CallAgent`.
nonisolated final class GeminiTranslationClient: NSObject, LiveTranslationSession, URLSessionWebSocketDelegate, @unchecked Sendable {
    enum Auth: Sendable {
        case vertexADC(projectOverride: String)
        case developerAPIKey(String)
    }

    struct Config: Sendable {
        var auth: Auth
        var sourceLanguage: String
        var targetLanguage: String?
        var wantsAudio: Bool
        var phrases: [String: String] = [:]
        var voice: TranslationVoice = .preset
        var presetVoiceName: String = GeminiLiveProtocol.defaultVoiceName
        var echoTargetLanguage: Bool = false
        #if DEBUG
        var customURL: URL? = nil
        var adcAuthOverride: GoogleADCAuth? = nil
        var goAwayQuietInputWindow: TimeInterval = GeminiTranslationClient.defaultGoAwayQuietInputWindow
        var finishDrainMaxSeconds: Double = GeminiTranslationClient.defaultFinishDrainMaxSeconds
        var handshakeTimeout: TimeInterval = GeminiTranslationClient.handshakeTimeout
        var dormantAfter: TimeInterval = GeminiTranslationClient.dormantAfter
        #endif
    }

    private static let pingInterval: TimeInterval = 5
    private static let pongTimeout: TimeInterval = 9
    private static let sweepInterval: TimeInterval = 5
    private static let handshakeTimeout: TimeInterval = 15
    private static let maximumReconnectDelay: TimeInterval = 8
    private static let dormantAfter: TimeInterval = 10
    /// 5 seconds at 16 kHz mono Int16 — covers OAuth refresh + WS setup + preroll.
    private static let replayBudgetBytes = 160_000
    /// Tail silence streamed during `finish()` to flush the clock-driven S2ST stream.
    private static let defaultFinishDrainMaxSeconds: Double = 7.0
    private static let drainSilence = GeminiLiveProtocol.audioChunkPayload(Data(count: 3_200)) // 100 ms
    private static let earlyRetryLimit = 3
    /// Matches `SilenceGate.microphone` (-50 dBFS) so room noise does not hold GoAway forever.
    private static let activeInputThreshold: Int16 = 104
    private static let defaultGoAwayQuietInputWindow: TimeInterval = 3.0
    private static let maxSanitizedErrorLength = 240

    private let config: Config
    private let diagnosticLabel: String
    private let adcAuth: GoogleADCAuth?
    private let goAwayQuietInputWindow: TimeInterval
    private let finishDrainMaxSeconds: Double
    private let handshakeTimeout: TimeInterval
    private let dormantAfter: TimeInterval
    private let queue = DispatchQueue(label: "com.ikuyu.verelay.gemini")
    private let stateLock = NSLock()
    private var failedFlag = false
    private var urlSession: URLSession!

    var onEvent: (@Sendable (TranslationEvent) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var sessionID = ""
    private var currentAccessToken: String?
    private var isStarted = false
    private var isRetired = false
    private var isClosing = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var isFinishing: Bool { !finishWaiters.isEmpty }
    private var isDormant = false
    private var isReconnecting = false
    private var everStarted = false
    private var authRetryAttempted = false
    private var reconnectAttempts = 0
    private var pendingRotation = false
    private var rotationDeadline: Date?
    private var plannedRotation = false
    private var lastAudioAt = Date()
    private var lastActiveInputAt = Date.distantPast
    private var lastPingAt = Date.distantPast
    private var pingOutstandingSince: Date?
    private var handshakeTimer: DispatchWorkItem?
    private var rotationRecheckTimer: DispatchWorkItem?
    private var sweepTimer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var pathSignature: String??
    private var wakeObserver: NSObjectProtocol?

    private var pendingAudio = TranslationAudioBuffer(budget: GeminiTranslationClient.replayBudgetBytes)
    private var sendInFlight = false
    private var receivedInput = false

    private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var audioGate = OutputAudioGate()
    private var segments: StreamSegmentTracker

    init(config: Config, diagnosticLabel: String = "unspecified") {
        self.config = config
        self.diagnosticLabel = diagnosticLabel
        #if DEBUG
        self.goAwayQuietInputWindow = config.goAwayQuietInputWindow
        self.finishDrainMaxSeconds = config.finishDrainMaxSeconds
        self.handshakeTimeout = config.handshakeTimeout
        self.dormantAfter = config.dormantAfter
        if let override = config.adcAuthOverride {
            self.adcAuth = override
        } else {
            switch config.auth {
            case .vertexADC(let projectOverride):
                self.adcAuth = GoogleADCAuth.shared(projectOverride: projectOverride)
            case .developerAPIKey:
                self.adcAuth = nil
            }
        }
        #else
        self.goAwayQuietInputWindow = Self.defaultGoAwayQuietInputWindow
        self.finishDrainMaxSeconds = Self.defaultFinishDrainMaxSeconds
        self.handshakeTimeout = Self.handshakeTimeout
        self.dormantAfter = Self.dormantAfter
        switch config.auth {
        case .vertexADC(let projectOverride):
            self.adcAuth = GoogleADCAuth.shared(projectOverride: projectOverride)
        case .developerAPIKey:
            self.adcAuth = nil
        }
        #endif
        segments = StreamSegmentTracker(
            sourceLanguage: config.sourceLanguage,
            targetLanguage: config.targetLanguage
        )
        super.init()

        let callbackQueue = OperationQueue()
        callbackQueue.name = "com.ikuyu.verelay.gemini.websocket"
        callbackQueue.maxConcurrentOperationCount = 1
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .responsiveData
        configuration.waitsForConnectivity = false
        urlSession = URLSession(
            configuration: configuration, delegate: self, delegateQueue: callbackQueue
        )
    }

    var isFailed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return failedFlag
    }

    private func setFailed(_ value: Bool) {
        stateLock.lock(); failedFlag = value; stateLock.unlock()
    }

    // MARK: - LiveTranslationSession

    func connect() {
        queue.async { [self] in
            guard task == nil, !isRetired else { return }
            lastAudioAt = Date()
            open(plannedRotation: false)
            startSweepTimer()
            startNetworkMonitor()
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in
                    self?.drop(reason: "system woke from sleep", disposition: .transient)
                }
            }
        }
    }

    func sendAudio(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        queue.async { [self] in
            guard !isRetired, !isClosing, !isFinishing else { return }
            let now = Date()
            lastAudioAt = now
            if SilenceGate.peak(of: pcm) > Int(Self.activeInputThreshold) {
                lastActiveInputAt = now
            }
            receivedInput = true
            pendingAudio.append(pcm)
            if isDormant {
                isDormant = false
                scheduleReconnect(reason: "audio resumed", immediately: true)
            }
            pump()
        }
    }

    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async { [self] in
                if isRetired || (isFailed && !isReconnecting) {
                    continuation.resume(returning: false)
                    return
                }
                if isStarted {
                    continuation.resume(returning: true)
                    return
                }
                let id = UUID()
                readyWaiters[id] = continuation
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.readyWaiters.removeValue(forKey: id)?.resume(returning: false)
                }
            }
        }
    }

    // Include one second of scheduling and send headroom beyond the
    // service's silence clock. A zero-input call needs no artificial audio.
    var liveFinishTimeout: Duration { .seconds(max(2, finishDrainMaxSeconds + 1)) }

    func finishLive() async { await finish(live: true) }
    func finish() async { await finish(live: false) }

    /// Streams silence frames to drain the clock-driven S2ST pipeline before
    /// closing. Empirically Vertex AI `v1` does not flush S2ST output on
    /// `audioStreamEnd: true` and stalls subsequent turns, so trailing silence
    /// is used instead. Never emits `.finished` if cancelled, failed, dropped,
    /// or timed out with unsent audio.
    private func finish(live: Bool) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    guard !isRetired else { continuation.resume(); return }
                    finishWaiters.append(continuation)
                    guard finishWaiters.count == 1 else { return }
                    if live, !receivedInput, !segments.isActive, !audioGate.isActive {
                        emit(.finished)
                        retire()
                        return
                    }
                    drain(started: .now(), tick: 0, silenceTicks: 0, sawActivity: false)
                }
            }
        } onCancel: {
            self.close()
        }
    }

    /// The socket queue owns the single drain for all finish callers. A
    /// disconnect, cancellation or late send completion runs on that queue too.
    private func drain(started: DispatchTime, tick: Int, silenceTicks: Int, sawActivity: Bool) {
        guard !isRetired else { return }
        guard isStarted, let task else {
            flushOpenAudioAndSegments(status: "interrupted")
            fail("Gemini session disconnected before finishing.")
            return
        }
        let maxSilenceTicks = Int(finishDrainMaxSeconds * 10)
        let pending = sendInFlight || pendingAudio.bytes > 0
        if pending && tick >= maxSilenceTicks + 30 {
            flushOpenAudioAndSegments(status: "interrupted")
            fail("Gemini session ended before all audio was sent.")
            return
        }
        let active = segments.isActive || audioGate.isActive
        let hadActivity = sawActivity || active
        if !pending {
            if (hadActivity && !active && silenceTicks >= 15) || silenceTicks >= maxSilenceTicks {
                flushOpenAudioAndSegments(status: "completed")
                if pendingAudio.discardedBytes > 0 {
                    fail("Gemini session ended before all audio was sent.")
                } else {
                    emit(.finished)
                    retire()
                }
                return
            }
            send(Self.drainSilence, on: task)
        }
        let sent = silenceTicks + (pending ? 0 : 1)
        queue.asyncAfter(deadline: started + .milliseconds((tick + 1) * 100)) { [weak self] in
            self?.drain(started: started, tick: tick + 1, silenceTicks: sent, sawActivity: hadActivity)
        }
    }

    func close() {
        queue.async { [self] in retire() }
    }

    private func retire() {
        guard !isRetired else { return }
        isRetired = true
        isClosing = true
        isStarted = false
        setFailed(true)
        handshakeTimer?.cancel()
        handshakeTimer = nil
        rotationRecheckTimer?.cancel()
        rotationRecheckTimer = nil
        sweepTimer?.cancel()
        sweepTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        pendingAudio.removeAll()
        resolveReady(false)
        let waiting = finishWaiters
        finishWaiters.removeAll()
        for continuation in waiting { continuation.resume() }
        urlSession.invalidateAndCancel()
    }

    // MARK: - Connection Lifecycle

    private func open(plannedRotation: Bool) {
        guard !isRetired else { return }
        generation &+= 1
        let activeGen = generation
        sessionID = UUID().uuidString
        isStarted = false
        isDormant = false
        pendingRotation = false
        rotationDeadline = nil
        rotationRecheckTimer?.cancel()
        rotationRecheckTimer = nil
        self.plannedRotation = plannedRotation
        pingOutstandingSince = nil
        lastPingAt = Date()
        setFailed(false)

        switch config.auth {
        case .developerAPIKey(let apiKey):
            currentAccessToken = nil
            openSocket(endpoint: .developer(apiKey: apiKey), generation: activeGen)
        case .vertexADC:
            guard let adcAuth else {
                fail("Gemini ADC authentication is not configured.")
                return
            }
            let canRetry = reconnectAttempts < Self.earlyRetryLimit
            Task { [weak self] in
                do {
                    let result = try await adcAuth.accessToken()
                    self?.queue.async { [weak self] in
                        guard let self, !self.isRetired, activeGen == self.generation else { return }
                        self.currentAccessToken = result.token
                        self.openSocket(
                            endpoint: .vertex(
                                projectID: result.resourceProject,
                                quotaProjectID: result.quotaProject,
                                accessToken: result.token
                            ),
                            generation: activeGen
                        )
                    }
                } catch let authError as GoogleADCAuth.AuthError {
                    // Retries do not display an error. Localize only the
                    // terminal failure so a busy UI cannot stall each attempt.
                    let message: String
                    if authError.isTransient && canRetry {
                        message = authError.failure.fallbackDescription
                    } else {
                        message = await MainActor.run { authError.failure.localizedMessage }
                    }
                    self?.queue.async { [weak self] in
                        guard let self, !self.isRetired, activeGen == self.generation else { return }
                        if authError.isTransient {
                            self.handleTransientFailure(reason: message)
                        } else {
                            self.fail("Gemini ADC: \(message)")
                        }
                    }
                } catch {
                    self?.queue.async { [weak self] in
                        guard let self, !self.isRetired, activeGen == self.generation else { return }
                        self.handleTransientFailure(reason: "ADC token refresh failed")
                    }
                }
            }
        }
    }

    private func openSocket(endpoint: GeminiLiveProtocol.Endpoint, generation activeGen: Int) {
        guard !isRetired, activeGen == generation else { return }
        #if DEBUG
        let request = GeminiLiveProtocol.makeWebSocketRequest(
            endpoint: endpoint,
            customURL: config.customURL
        )
        #else
        let request = GeminiLiveProtocol.makeWebSocketRequest(endpoint: endpoint)
        #endif
        let wsTask = urlSession.webSocketTask(with: request)
        task = wsTask
        sendInFlight = false
        let setup = GeminiLiveProtocol.setupPayload(
            modelResource: endpoint.modelResource,
            sourceLanguage: config.sourceLanguage,
            targetLanguage: config.targetLanguage,
            echoTargetLanguage: config.echoTargetLanguage,
            phrases: config.phrases,
            voice: config.voice,
            presetVoiceName: config.presetVoiceName
        )

        let modeDesc = config.targetLanguage == nil ? "transcribe" : "translate"
        let targetDesc = config.targetLanguage.map(GeminiLiveProtocol.mapLanguageCode) ?? "none"
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] connecting to gemini-4-live-translate "
                + "(\(modeDesc) \(self.config.sourceLanguage)→\(targetDesc))"
        )

        wsTask.resume()
        receive(generation: activeGen)
        startHandshakeTimer(generation: activeGen)

        send(setup, on: wsTask)
    }

    private func startHandshakeTimer(generation activeGen: Int) {
        handshakeTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, activeGen == self.generation, !self.isStarted, !self.isRetired else { return }
            self.drop(reason: "setupComplete timed out", disposition: .transient)
        }
        handshakeTimer = item
        queue.asyncAfter(deadline: .now() + handshakeTimeout, execute: item)
    }

    private func resolveReady(_ ready: Bool) {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: ready) }
    }

    private func drop(reason: String, disposition: GeminiLiveProtocol.CloseDisposition) {
        guard !isRetired, !isClosing, task != nil else { return }
        let safeReason = sanitizeError(reason)
        let usedToken = currentAccessToken
        handshakeTimer?.cancel()
        handshakeTimer = nil
        rotationRecheckTimer?.cancel()
        rotationRecheckTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isStarted = false
        flushOpenAudioAndSegments(status: "interrupted")

        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] gemini socket closed (\(String(describing: disposition))): \(safeReason)"
        )

        if isFinishing {
            fail("Gemini session disconnected before finishing.")
            return
        }
        switch disposition {
        case .fatal:
            fail("Gemini: \(safeReason)")
            return
        case .authInvalid:
            if !authRetryAttempted, let adcAuth, let usedToken {
                authRetryAttempted = true
                Task { [weak self] in
                    await adcAuth.invalidateIfCurrent(usedToken)
                    self?.queue.async { [weak self] in
                        self?.scheduleReconnect(reason: "refreshing expired ADC token", immediately: true)
                    }
                }
                return
            }
            fail("Gemini authentication rejected: \(safeReason)")
            return
        case .inactivity:
            if everStarted, pendingAudio.bytes == 0, Date().timeIntervalSince(lastAudioAt) >= dormantAfter {
                isDormant = true
                reconnectAttempts = 0
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] gemini idle close; dormant until speech resumes"
                )
                return
            }
            // A close before setup is a failed attempt, even when the
            // service calls the reason inactivity.
            handleTransientFailure(reason: safeReason)
            return
        case .transient:
            handleTransientFailure(reason: safeReason)
        }
    }

    private func handleTransientFailure(reason: String) {
        let safeReason = sanitizeError(reason)
        guard reconnectAttempts < Self.earlyRetryLimit else {
            fail(pendingAudio.setupFailure("Gemini connection failed before ready: \(safeReason)",
                                           label: diagnosticLabel, sampleRate: 16_000))
            return
        }
        scheduleReconnect(reason: safeReason)
    }

    private func scheduleReconnect(reason: String, immediately: Bool = false) {
        guard !isRetired, !isReconnecting else { return }
        if everStarted, !immediately, pendingAudio.bytes == 0,
           Date().timeIntervalSince(lastAudioAt) >= dormantAfter {
            isDormant = true
            reconnectAttempts = 0
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] no audio for \(Int(self.dormantAfter))s; leaving gemini socket dormant"
            )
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
            self.open(plannedRotation: false)
        }
    }

    private func rotateGracefullyIfReady() {
        guard pendingRotation, !isRetired, !isClosing, !isFinishing else { return }
        let now = Date()
        let deadlineReached = rotationDeadline.map { now >= $0 } ?? false
        let hasPendingSend = sendInFlight || pendingAudio.bytes > 0
        let outputIdle = !audioGate.isActive && !segments.isActive
        let inputQuiet = now.timeIntervalSince(lastActiveInputAt) >= goAwayQuietInputWindow
        guard deadlineReached || (!hasPendingSend && outputIdle && inputQuiet) else {
            scheduleRotationRecheck()
            return
        }
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] rotating gemini session after GoAway (forced=\(deadlineReached))"
        )
        pendingRotation = false
        rotationDeadline = nil
        rotationRecheckTimer?.cancel()
        rotationRecheckTimer = nil
        handshakeTimer?.cancel()
        handshakeTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isStarted = false
        // Anything still open here was cut off by the GoAway deadline; an idle
        // rotation has nothing to flush.
        flushOpenAudioAndSegments(status: "interrupted")
        open(plannedRotation: true)
    }

    private func scheduleRotationRecheck() {
        guard rotationRecheckTimer == nil, pendingRotation, !isRetired, !isClosing else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rotationRecheckTimer = nil
            self.rotateGracefullyIfReady()
        }
        rotationRecheckTimer = item
        queue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private func fail(_ message: String) {
        guard !isRetired else { return }
        let safe = sanitizeError(message)
        BridgeLog.socket.error(
            "[\(self.diagnosticLabel)] gemini failed: \(safe)"
        )
        setFailed(true)
        emit(.failed(safe))
        retire()
    }

    /// Strips active credentials and Google token patterns before any error
    /// reaches `BridgeLog` (which is public) or UI.
    private func sanitizeError(_ raw: String) -> String {
        var result = raw
        if case .developerAPIKey(let key) = config.auth, !key.isEmpty {
            result = result.replacingOccurrences(of: key, with: "[redacted]")
        }
        if let token = currentAccessToken, !token.isEmpty {
            result = result.replacingOccurrences(of: token, with: "[redacted]")
        }
        for (pattern, replacement) in [
            (#"(?i)bearer\s+[A-Za-z0-9._~+/-]+=*"#, "Bearer [redacted]"),
            (#"(?:ya29\.[A-Za-z0-9._-]+|AIza[A-Za-z0-9_-]{10,})"#, "[redacted]"),
        ] {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        result = result
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if result.count > Self.maxSanitizedErrorLength {
            result = String(result.prefix(Self.maxSanitizedErrorLength)) + "…"
        }
        return result
    }

    // MARK: - Keepalive & Network Monitoring

    private func startSweepTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.sweepInterval,
            repeating: Self.sweepInterval,
            leeway: .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in self?.sweep() }
        sweepTimer = timer
        timer.resume()
    }

    private func sweep() {
        guard !isRetired, !isClosing else { return }
        if pendingRotation {
            rotateGracefullyIfReady()
            if task == nil { return }
        }
        guard let task, isStarted else { return }
        let now = Date()
        if let since = pingOutstandingSince {
            if now.timeIntervalSince(since) >= Self.pongTimeout {
                drop(reason: "no pong for \(Int(Self.pongTimeout))s", disposition: .transient)
            }
            return
        }
        guard now.timeIntervalSince(lastPingAt) >= Self.pingInterval else { return }
        lastPingAt = now
        pingOutstandingSince = now
        let pinged = generation
        task.sendPing { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard pinged == self.generation else { return }
                if let error {
                    self.drop(reason: "ping failed: \(error.localizedDescription)", disposition: .transient)
                } else {
                    self.pingOutstandingSince = nil
                }
            }
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature: String? = path.status == .satisfied
                ? path.availableInterfaces
                    .map(\.name)
                    .filter { !$0.hasPrefix("awdl") && !$0.hasPrefix("utun") && !$0.hasPrefix("llw") }
                    .sorted()
                    .joined(separator: ",")
                : nil
            self.queue.async {
                guard !self.isRetired else { return }
                defer { self.pathSignature = signature }
                guard let previous = self.pathSignature, previous != signature, signature != nil else { return }
                if self.task != nil {
                    self.drop(reason: "network path changed", disposition: .transient)
                }
            }
        }
        pathMonitor = monitor
        monitor.start(queue: queue)
    }

    // MARK: - Outbound Queue

    private func pump() {
        guard !sendInFlight, isStarted, let task, let pcm = pendingAudio.popFirst() else { return }
        send(GeminiLiveProtocol.audioChunkPayload(pcm), on: task)
    }

    private func send(_ text: String, on task: URLSessionWebSocketTask) {
        sendInFlight = true
        let sentGen = generation
        task.send(.string(text)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard sentGen == self.generation, self.task === task else { return }
                self.sendInFlight = false
                if let error, !self.isClosing {
                    self.handleSocketFailure(task: task, error: error)
                    return
                }
                self.pump()
            }
        }
    }

    // MARK: - Inbound Receive & Delegate

    private func receive(generation activeGen: Int) {
        guard activeGen == generation, let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard activeGen == self.generation, self.task === task else { return }
                switch result {
                case .failure(let error):
                    if self.isClosing { self.setFailed(true); return }
                    self.handleSocketFailure(task: task, error: error)
                case .success(let message):
                    switch message {
                    case .data(let data): self.handle(data)
                    case .string(let text): self.handle(Data(text.utf8))
                    @unknown default: break
                    }
                    self.receive(generation: activeGen)
                }
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let code = closeCode.rawValue
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        queue.async { [self] in
            guard webSocketTask === self.task, !self.isClosing, !self.isRetired else { return }
            let disposition = GeminiLiveProtocol.classifyClose(code: code, reason: reasonText)
            let summary = reasonText.isEmpty ? "WS \(code)" : "WS \(code): \(reasonText)"
            self.drop(reason: summary, disposition: disposition)
        }
    }

    private func handleSocketFailure(task: URLSessionWebSocketTask, error: Error) {
        guard task === self.task else { return }
        let code = task.closeCode.rawValue
        let reasonText = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if code != 0 {
            let disposition = GeminiLiveProtocol.classifyClose(code: code, reason: reasonText)
            let summary = reasonText.isEmpty ? "WS \(code)" : "WS \(code): \(reasonText)"
            drop(reason: summary, disposition: disposition)
            return
        }
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        if httpStatus == 401 {
            drop(reason: "HTTP 401 Unauthorized", disposition: .authInvalid)
        } else if httpStatus == 403 || httpStatus == 400 || httpStatus == 404 {
            drop(reason: "HTTP \(httpStatus)", disposition: .fatal)
        } else {
            drop(reason: error.localizedDescription, disposition: .transient)
        }
    }

    private func handle(_ data: Data) {
        let message = GeminiLiveProtocol.decodeServerMessage(data)
        switch message {
        case .setupComplete:
            handshakeTimer?.cancel()
            handshakeTimer = nil
            isStarted = true
            everStarted = true
            reconnectAttempts = 0
            segments.resetStream(sessionID)
            if !plannedRotation {
                emit(.streamStarted(sessionID))
            }
            plannedRotation = false
            pump()
            emit(.sessionReady)
            resolveReady(true)

        case .serverContent(let content):
            if content.strippedControlMarker {
                BridgeLog.socket.notice("[\(self.diagnosticLabel)] gemini stripped [catch-up> control token")
            }
            apply(content)

        case .goAway(let timeLeft):
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] gemini GoAway received (timeLeft=\(String(format: "%.1f", timeLeft))s)"
            )
            pendingRotation = true
            rotationDeadline = Date().addingTimeInterval(max(3, timeLeft - 5))
            rotateGracefullyIfReady()

        case .error(let msg):
            drop(reason: msg, disposition: .fatal)

        case .ignored:
            break
        }
    }

    private func apply(_ content: GeminiLiveProtocol.ServerContent) {
        var sampleCount = 0
        var hadVoiceAudio = false

        for rawChunk in content.audioChunks {
            sampleCount += rawChunk.count / MemoryLayout<Int16>.size
            let gated = audioGate.process(rawChunk)
            if gated.hadVoiceAudio { hadVoiceAudio = true }
            emitAudioActions(gated.actions, closeStatus: "completed")
        }

        if hadVoiceAudio || !(content.inputText ?? "").isEmpty || !(content.outputText ?? "").isEmpty {
            // Only clear the auth-retry guard once real content arrives, so
            // repeated auth rejections immediately after setupComplete fail fast.
            authRetryAttempted = false
        }

        let segmentEvents = segments.accept(
            inputText: content.inputText,
            outputText: content.outputText,
            hadVoiceAudio: hadVoiceAudio,
            sampleCount: sampleCount
        )
        for event in segmentEvents {
            emit(event)
        }

        if pendingRotation {
            rotateGracefullyIfReady()
        }
    }

    private func flushOpenAudioAndSegments(status: String) {
        emitAudioActions(audioGate.closeIfActive(), closeStatus: status)
        for event in segments.closeOpen(status: status) {
            emit(event)
        }
    }

    private func emitAudioActions(_ actions: [OutputAudioGate.Action], closeStatus: String) {
        guard config.targetLanguage != nil, config.wantsAudio else { return }
        for action in actions {
            switch action {
            case .opened(let id):
                emitAudioEvent(.responseOpened, responseID: id)
            case .audio(let id, let pcm):
                emitAudioEvent(.audio(pcm), responseID: id)
            case .closed(let id):
                emitAudioEvent(.audioComplete, responseID: id)
                emitAudioEvent(.responseFinished(closeStatus), responseID: id)
            }
        }
    }

    private func emit(_ event: TranslationEvent) {
        onEvent?(event)
    }

    private func emitAudioEvent(_ event: TranslationEvent, responseID: String) {
        let identity = TranslationEvent.Identity(
            streamID: sessionID,
            itemID: nil,
            responseID: responseID
        )
        onEvent?(.identified(identity, event))
    }
}
